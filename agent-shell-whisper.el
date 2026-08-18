;;; agent-shell-whisper.el --- Voice dictation for agent-shell -*- lexical-binding: t; -*-

;; Author: Wanderson Ferreira
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (agent-shell "0.1.0") (whisper "0.1.0"))
;; Keywords: convenience, tools, ai, speech
;; URL: https://github.com/xenodium/agent-shell

;;; Commentary:

;; Speak your prompts to `agent-shell'.
;;
;; This glues natrys/whisper.el (offline speech-to-text via whisper.cpp) onto
;; xenodium/agent-shell so a single key toggles the microphone.  On stop,
;; whisper.cpp transcribes locally and drops the text at the agent-shell
;; prompt -- ready to edit, or auto-submitted.
;;
;; The integration is intentionally thin.  `whisper-run' already records,
;; transcribes and inserts the result at the point where it was invoked, in
;; whatever buffer was current.  All we add is:
;;
;;   1. Move point to the prompt input before recording, so the text lands in
;;      the right place even if point has drifted.
;;   2. An entry on `whisper-after-insert-hook' that (optionally) submits the
;;      prompt once the asynchronous transcription finishes.
;;
;; Prerequisites:
;;   - FFmpeg (recording), a C++ compiler and CMake (whisper.cpp builds on
;;     first run).  See the whisper.el README.
;;   - On macOS, Emacs needs microphone permission or recording fails
;;     silently: https://github.com/natrys/whisper.el/wiki/MacOS-Configuration
;;
;; Usage:
;;
;;   (require 'agent-shell-whisper)
;;   (agent-shell-whisper-setup)        ; installs default keys + submit hook
;;
;; then, inside an agent shell:
;;
;;   C-c C-v   toggle dictation -> insert transcription at the prompt
;;   C-c M-v   toggle dictation -> insert *and* submit when done
;;
;; Or bind the commands yourself and skip `agent-shell-whisper-setup'; the
;; submit hook is installed at load time regardless (it is a no-op outside
;; agent-shell buffers).

;;; Code:

(require 'agent-shell)
(require 'whisper)

(declare-function agent-shell-viewport-compose-send "agent-shell-viewport" (&optional keep-composing))

(defgroup agent-shell-whisper nil
  "Voice dictation for `agent-shell' via whisper.el."
  :group 'agent-shell
  :prefix "agent-shell-whisper-")

(defcustom agent-shell-whisper-dictate-key "C-c C-v"
  "Key bound to `agent-shell-whisper-dictate' by `agent-shell-whisper-setup'."
  :type 'key-sequence
  :group 'agent-shell-whisper)

(defcustom agent-shell-whisper-dictate-and-send-key "C-c M-v"
  "Key bound to `agent-shell-whisper-dictate-and-send'.
Applied by `agent-shell-whisper-setup'."
  :type 'key-sequence
  :group 'agent-shell-whisper)

(defvar-local agent-shell-whisper--pending-submit nil
  "When non-nil, submit the prompt once the transcription is inserted.
Set per-buffer when dictation is started with a submit request, and
cleared by `agent-shell-whisper--after-insert'.")

(defun agent-shell-whisper--prompt-buffer-p ()
  "Return non-nil when the current buffer accepts an agent-shell prompt."
  (derived-mode-p 'agent-shell-mode 'agent-shell-viewport-edit-mode))

(defun agent-shell-whisper--submit-function ()
  "Return the submit command for the current prompt buffer, or nil.

`agent-shell-mode' submits with `agent-shell-submit'; a viewport compose
buffer (`agent-shell-viewport-edit-mode', used when
`agent-shell-prefer-viewport-interaction' is non-nil) submits with
`agent-shell-viewport-compose-send'."
  (cond
   ((derived-mode-p 'agent-shell-mode) #'agent-shell-submit)
   ((derived-mode-p 'agent-shell-viewport-edit-mode)
    #'agent-shell-viewport-compose-send)))

;;;###autoload
(defun agent-shell-whisper-dictate (&optional and-submit)
  "Toggle voice dictation into the current agent-shell prompt.

The first call starts recording from the microphone.  Call again to
stop; whisper.cpp then transcribes the audio offline and inserts the
text at the prompt, ready to edit or send.

With prefix argument AND-SUBMIT (non-nil), submit the prompt to the
agent as soon as the transcription is inserted.  Works in the shell
buffer and in a viewport compose buffer alike.

On the first ever run whisper.el may build whisper.cpp and download a
model; that is whisper's own one-time setup, not part of dictation."
  (interactive "P")
  (cond
   ;; A record/transcribe cycle is already live: hand back to whisper, whose
   ;; `whisper-run' stops recording (starting transcription) or cancels an
   ;; in-flight transcription.  The submit flag was set when we started.
   ((or (whisper-recording-p) (whisper-transcribing-p))
    (whisper-run))
   (t
    (unless (agent-shell-whisper--prompt-buffer-p)
      (user-error "Not in an agent shell prompt"))
    ;; Land the transcription at the prompt input.  `whisper-run' captures the
    ;; current buffer and point as its insertion marker, so this must happen
    ;; before we call it.
    (goto-char (point-max))
    (setq-local agent-shell-whisper--pending-submit (and and-submit t))
    (whisper-run))))

;;;###autoload
(defun agent-shell-whisper-dictate-and-send ()
  "Toggle dictation and submit the prompt once transcription is inserted.
Convenience wrapper around `agent-shell-whisper-dictate' with a submit
request, for binding to its own key."
  (interactive)
  (agent-shell-whisper-dictate t))

(defun agent-shell-whisper--after-insert ()
  "Post-transcription handler for agent-shell buffers.

Runs from `whisper-after-insert-hook' in the buffer that received the
text.  A no-op outside agent-shell prompt buffers, so it is safe to keep
on the global hook.  Moves point to the end of the prompt (so you can
keep typing) and submits when dictation asked for it."
  (when (agent-shell-whisper--prompt-buffer-p)
    (goto-char (point-max))
    (when agent-shell-whisper--pending-submit
      (setq-local agent-shell-whisper--pending-submit nil)
      (when-let* ((submit (agent-shell-whisper--submit-function)))
        (condition-case err
            (funcall submit)
          (user-error
           ;; e.g. "Busy, please wait" when the session is not ready yet.
           (message "agent-shell-whisper: %s -- prompt left for manual submit"
                    (error-message-string err))))))))

;; The submit-after-transcription feature is inherently asynchronous, so it
;; needs this one hook.  It is guarded by a major-mode check and does nothing
;; in non-agent-shell buffers, so installing it globally at load is harmless.
(add-hook 'whisper-after-insert-hook #'agent-shell-whisper--after-insert)

;;;###autoload
(defun agent-shell-whisper-setup ()
  "Bind the default dictation keys in the agent-shell prompt keymaps.

Binds `agent-shell-whisper-dictate-key' and
`agent-shell-whisper-dictate-and-send-key' in both `agent-shell-mode-map'
and `agent-shell-viewport-edit-mode-map', so dictation works whether the
prompt is entered in the shell buffer or in a viewport compose buffer
\(when `agent-shell-prefer-viewport-interaction' is non-nil).  The submit
hook is already installed at load, so calling this is optional -- skip it
and bind the commands yourself if you prefer other keys."
  (interactive)
  (dolist (map (list agent-shell-mode-map agent-shell-viewport-edit-mode-map))
    (keymap-set map agent-shell-whisper-dictate-key
                #'agent-shell-whisper-dictate)
    (keymap-set map agent-shell-whisper-dictate-and-send-key
                #'agent-shell-whisper-dictate-and-send)))

(provide 'agent-shell-whisper)
;;; agent-shell-whisper.el ends here
