;;; gptel-eval.el --- Watch an LLM use the graph tools via gptel -*- lexical-binding: t; -*-

;;; Commentary:

;; Batch harness: asks a set of questions through `gptel-request' with
;; the org-roam-lbug tools enabled and records every tool call (with the
;; Cypher the model wrote), the tool results and the final answer.
;;
;;   eask emacs --batch -L . -l dev/gptel-eval.el -f gptel-eval-main \
;;     DB-FILE ROAM-DIR MODEL QUESTIONS-FILE OUT-FILE
;;
;; Needs DEEPSEEK_API_KEY.  MODEL is e.g. deepseek-flash.

;;; Code:

(require 'org-roam-lbug-gptel)

(defvar gptel-eval--calls nil
  "Tool calls of the current question, newest first.")

(defun gptel-eval--record (name args result)
  "Remember tool call NAME with ARGS and RESULT."
  (push `((tool . ,name)
          (args . ,(org-roam-lbug-json (or args :null)))
          (ok . ,(if (string-prefix-p "Error" result) :false t))
          (result . ,(if (> (length result) 700)
                         (concat (substring result 0 700) "…")
                       result)))
        gptel-eval--calls))

(defun gptel-eval--ask (question timeout)
  "Ask QUESTION; return an alist describing the run."
  (setq gptel-eval--calls nil)
  (let* ((answer nil) (err nil) (reasoning 0)
         (t0 (float-time))
         (fsm (with-current-buffer (get-buffer-create "*gptel-eval*")
                (erase-buffer)
                (gptel-request question
                  :system org-roam-lbug-gptel-system-prompt
                  :stream nil
                  :callback
                  (lambda (resp info)
                    (pcase resp
                      ((pred stringp) (setq answer (concat answer resp)))
                      (`(reasoning . ,text)
                       (when (stringp text) (cl-incf reasoning (length text))))
                      (`(tool-result . ,_))
                      ('abort (setq err "aborted"))
                      ('nil (setq err (format "%s" (plist-get info :status))))))))))
    (while (and (not (memq (gptel-fsm-state fsm) '(DONE ERRS ABRT)))
                (< (- (float-time) t0) timeout)
                (< (length gptel-eval--calls) 25))
      (accept-process-output nil 0.2))
    (unless (memq (gptel-fsm-state fsm) '(DONE ERRS ABRT))
      (setq err (format "stopped in state %s after %d calls"
                        (gptel-fsm-state fsm) (length gptel-eval--calls)))
      (ignore-errors (gptel-abort (get-buffer "*gptel-eval*"))))
    `((question . ,question)
      (seconds . ,(round (- (float-time) t0)))
      (error . ,(or err :null))
      (reasoning_chars . ,reasoning)
      (calls . ,(vconcat (reverse gptel-eval--calls)))
      (answer . ,(or answer :null)))))

(defun gptel-eval-main ()
  "Batch entry point, see the commentary."
  (pcase-let ((`(,db ,roam ,model ,qfile ,out) command-line-args-left))
    (setq command-line-args-left nil)
    (setq org-roam-lbug-db-file db
          org-roam-directory roam
          gptel-backend (gptel-make-deepseek "DeepSeek"
                          :key (getenv "DEEPSEEK_API_KEY") :stream nil)
          gptel-model (intern model)
          gptel-use-tools t
          gptel-confirm-tool-calls nil
          gptel-tools (org-roam-lbug-gptel-register))
    (add-hook 'org-roam-lbug-tools-call-hook #'gptel-eval--record)
    (let* ((questions (with-temp-buffer
                        (insert-file-contents qfile)
                        (read (current-buffer))))
           (results
            (mapcar (lambda (q)
                      (message "[%s] %s" model q)
                      (let ((r (gptel-eval--ask q 300)))
                        (message "  -> %ss, %d calls, error=%s"
                                 (alist-get 'seconds r) (length (alist-get 'calls r))
                                 (alist-get 'error r))
                        r))
                    questions)))
      (make-directory (file-name-directory out) t)
      (let ((coding-system-for-write 'utf-8)) (with-temp-file out
        (insert (org-roam-lbug-json `((model . ,model) (results . ,(vconcat results)))))))
      (message "wrote %s" out))))

;;; gptel-eval.el ends here
