(in-package :oq)

;;; opencode configuration: one provider, one model per engine, each with its real context window.
;;; Key names follow opencode's docs as read on 2026-12-22 (providers, settings, limit.context).

(defun opencode-config (config)
  (let ((models (make-hash-table :test 'equal)))
    (dolist (name (engine-names))
      (let ((profile (load-engine name)))
        (setf (gethash (getf profile :client-model) models)
              (let ((model (obj "name" (getf profile :description)
                                "limit" (obj "context" (getf profile :context)
                                             "output" (getf profile :max-output)))))
                ;; What the engine itself calls the model, when it is not our name for it.
                (when (getf profile :server-model)
                  (setf (gethash "modelID" model) (getf profile :server-model)))
                model))))
    (obj "providers"
         (obj "oq"
              (obj "name" "one-click-qwen"
                   "package" "@ai-sdk/openai-compatible"
                   "settings" (obj "baseURL" (local-url (getf config :local-port) "/v1")
                                   "apiKey" (engine-api-key))
                   "models" models)))))

(defun merge-json (base addition)
  "ADDITION merged into BASE, object by object; other values in BASE are replaced."
  (cond ((and (hash-table-p base) (hash-table-p addition))
         (maphash (lambda (k v) (setf (gethash k base) (merge-json (gethash k base) v))) addition)
         base)
        (t addition)))

(defun opencode-command (&key write)
  (let* ((config (load-config))
         (ours (opencode-config config)))
    (cond ((not write)
           (say "Add this to your opencode config (~~/.config/opencode/opencode.json), or run: oq opencode --write~%")
           (say "~a" (to-json ours :pretty t)))
          (t
           (let* ((dir (uiop:ensure-directory-pathname
                        (getenv "OQ_OPENCODE_DIR"
                                (namestring (merge-pathnames ".config/opencode/" (user-homedir-pathname))))))
                  (file (merge-pathnames "opencode.json" dir))
                  (existing (if (probe-file file)
                                (handler-case (from-json (read-file file))
                                  (error ()
                                    (fail "~a is not plain JSON (comments?), so it was left alone.~%Add the entry by hand; print it with: oq opencode" (namestring file))))
                                (obj "$schema" "https://opencode.ai/config.json"))))
             (when (probe-file file)
               (uiop:copy-file file (format nil "~a.bak" (namestring file))))
             ;; Our own entry is replaced whole, so a field an older oq wrote does not linger.
             (let ((providers (gethash "providers" existing)))
               (when (hash-table-p providers) (remhash "oq" providers)))
             (write-private-file file (to-json (merge-json existing ours) :pretty t))
             (say "Wrote the oq provider to ~a~@[ (previous version kept as opencode.json.bak)~]."
                  (namestring file) (probe-file (format nil "~a.bak" (namestring file)))))))))
