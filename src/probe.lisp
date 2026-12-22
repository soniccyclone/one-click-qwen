(in-package :oq)

;;; Talking to the model server: the smoke test and the context acceptance test.

(defun chat-headers (api-key)
  `(("Authorization" . ,(format nil "Bearer ~a" api-key))
    ("Content-Type" . "application/json")))

(defun chat-once (base-url api-key body)
  "One non-streamed chat completion. Returns parsed JSON."
  (from-json (dex:post (format nil "~a/v1/chat/completions" base-url)
                       :headers (chat-headers api-key) :content (to-json body)
                       :connect-timeout 10 :read-timeout 7200 :force-string t)))

(defun chat-stream (base-url api-key body)
  "One streamed chat completion, timed. Returns a plist:
:text :reasoning :tool-names :ttft (seconds to the first generated token) :total (seconds)
:prompt-tokens :completion-tokens :tps (generated tokens per second after the first)."
  (setf (gethash "stream" body) t
        (gethash "stream_options" body) (obj "include_usage" t))
  (let* ((start (get-internal-real-time))
         (stream (dex:post (format nil "~a/v1/chat/completions" base-url)
                           :headers (chat-headers api-key) :content (to-json body)
                           :connect-timeout 10 :read-timeout 7200 :want-stream t))
         (stream (if (subtypep (stream-element-type stream) 'character)
                     stream
                     (flexi-streams:make-flexi-stream stream :external-format :utf-8)))
         (text (make-string-output-stream))
         (reasoning (make-string-output-stream))
         (tool-names '())
         (ttft nil) (usage nil) (chunks 0))
    (unwind-protect
         (loop for line = (read-line stream nil)
               while line
               do (let ((line (string-right-trim '(#\Return) line)))
                    (when (and (> (length line) 5) (string= "data:" line :end2 5))
                      (let ((payload (string-left-trim " " (subseq line 5))))
                        (unless (string= payload "[DONE]")
                          (let* ((event (ignore-errors (from-json payload)))
                                 (delta (jget event "choices" 0 "delta"))
                                 (content (jget delta "content"))
                                 (thought (or (jget delta "reasoning_content") (jget delta "reasoning")))
                                 (calls (jget delta "tool_calls")))
                            (when (jget event "usage") (setf usage (jget event "usage")))
                            (when (or (and (stringp content) (plusp (length content)))
                                      (and (stringp thought) (plusp (length thought)))
                                      calls)
                              (incf chunks)
                              (unless ttft (setf ttft (elapsed-since start))))
                            (when (stringp content) (write-string content text))
                            (when (stringp thought) (write-string thought reasoning))
                            (when calls
                              (loop for call across calls
                                    for name = (jget call "function" "name")
                                    when name do (push name tool-names)))))))))
      (close stream))
    (let* ((total (elapsed-since start))
           (completion (or (jget usage "completion_tokens") chunks))
           (decode-time (and ttft (- total ttft))))
      (list :text (get-output-stream-string text)
            :reasoning (get-output-stream-string reasoning)
            :tool-names (nreverse tool-names)
            :ttft ttft :total total
            :prompt-tokens (jget usage "prompt_tokens")
            :completion-tokens completion
            :tps (and decode-time (> decode-time 0.05) (> completion 1)
                      (/ (1- completion) decode-time))))))

;;; Reaching the engine

(defun call-with-engine (function)
  "Call FUNCTION with (base-url api-key model-id pod-id). Uses OQ_ENGINE_URL when set (for
testing against any OpenAI-compatible server), else a short-lived tunnel to the current pod."
  (let ((api-key (or (getenv "OQ_ENGINE_KEY") (engine-api-key)))
        (direct (getenv "OQ_ENGINE_URL")))
    (flet ((model-id (base)
             (let ((models (from-json (dex:get (format nil "~a/v1/models" base)
                                               :headers (chat-headers api-key)
                                               :connect-timeout 5 :read-timeout 20 :force-string t))))
               (or (jget models "data" 0 "id")
                   (fail "The model server lists no models.")))))
      (if direct
          (funcall function direct api-key (model-id direct) nil)
          (let* ((pod-id (or (getf (read-state) :pod-id)
                             (jget (first (our-pods)) "id")
                             (fail "No pod is running. Start one with: oq up --yes")))
                 (pod (get-pod pod-id))
                 (port (+ 18004 (random 1000)))
                 (tunnel nil))
            (multiple-value-bind (host ssh-port) (pod-ssh-endpoint pod)
              (unless host (fail "Pod ~a is not reachable yet (~a)." pod-id (jget pod "status")))
              (unwind-protect
                   (progn
                     (setf tunnel (start-tunnel host ssh-port port (getf (load-config) :local-port)
                                                :strict (and (probe-file (known-hosts-path)) t)))
                     (wait-until "the model server" 60 2
                                 (lambda () (engine-ready-p port api-key)))
                     (let ((base (local-url port)))
                       (funcall function base api-key (model-id base) pod-id)))
                (stop-tunnel tunnel))))))))

;;; Smoke test

(defun smoke ()
  (call-with-engine
   (lambda (base api-key model pod-id)
     (declare (ignore pod-id))
     (say "1. Models: ~a" model)
     (let ((r (chat-stream base api-key
                           (obj "model" model "max_tokens" 400
                                "messages" (vector (obj "role" "user" "content"
                                                        "Explain in about 150 words what a Unix pipe is."))))))
       (unless (plusp (+ (length (getf r :text)) (length (getf r :reasoning))))
         (fail "The model returned no text."))
       (say "2. Streaming: ~d tokens, first token after ~,2fs~@[, ~d tok/s~]"
            (getf r :completion-tokens) (getf r :ttft) (and (getf r :tps) (round (getf r :tps)))))
     (let ((r (chat-stream base api-key
                           (obj "model" model "max_tokens" 400
                                "messages" (vector (obj "role" "user" "content"
                                                        "What is the weather in Dublin right now? Use the tool."))
                                "tools" (vector
                                         (obj "type" "function"
                                              "function"
                                              (obj "name" "get_weather"
                                                   "description" "Current weather for a city."
                                                   "parameters"
                                                   (obj "type" "object"
                                                        "properties" (obj "city" (obj "type" "string"))
                                                        "required" (vector "city")))))))))
       (unless (member "get_weather" (getf r :tool-names) :test #'string=)
         (fail "The model did not call the tool. It said: ~a" (getf r :text)))
       (say "3. Tool call: get_weather was called."))
     (say "Smoke test passed.")
     t)))

;;; Context test

(defparameter *words*
  #("amber" "basalt" "cedar" "delta" "ember" "fjord" "granite" "harbor" "indigo" "juniper"
    "kelp" "lantern" "meadow" "nickel" "orchid" "pewter" "quartz" "russet" "saffron" "tundra"
    "umber" "velvet" "willow" "yarrow" "zephyr" "anchor" "bramble" "copper" "dune" "estuary"))

(defun filler-line (state index)
  "One line of varied filler text. STATE is a cons holding a linear congruential generator."
  (flet ((word ()
           (setf (car state) (mod (+ (* (car state) 1103515245) 12345) 2147483648))
           (aref *words* (mod (ash (car state) -8) (length *words*)))))
    (format nil "Record ~6,'0d: the ~a ~a moved past the ~a ~a toward the ~a ~a.~%"
            index (word) (word) (word) (word) (word) (word))))

(defun needle-line (label code)
  (format nil "IMPORTANT: the secret code for ~a is ~a. Remember it.~%" label code))

(defun build-haystack (lines seed needles)
  "LINES lines of filler with NEEDLES (label code position-fraction) placed among them."
  (let ((state (cons seed nil))
        (places (mapcar (lambda (n) (cons (floor (* lines (third n))) n)) needles)))
    (with-output-to-string (out)
      (format out "Session ~a. The following is a long log. Three lines in it are marked IMPORTANT.~%" seed)
      (dotimes (i lines)
        (let ((needle (cdr (assoc i places))))
          (when needle (write-string (needle-line (first needle) (second needle)) out)))
        (write-string (filler-line state i) out)))))

(defun tokens-per-line (base api-key model)
  "Ask the server how many tokens a known number of filler lines is."
  (let* ((lines 400)
         (reply (chat-once base api-key
                           (obj "model" model "max_tokens" 1
                                "messages" (vector (obj "role" "user"
                                                        "content" (build-haystack lines 7 '()))))))
         (tokens (or (jget reply "usage" "prompt_tokens")
                     (fail "The server did not report token usage, so prompt sizes cannot be set."))))
    (/ tokens (float lines))))

(defun pod-memory (pod-id)
  "VRAM used (MiB) and host RAM used (MiB) on the pod, or NILs."
  (flet ((number-from (command)
           (handler-case
               (let ((out (jget (exec-in-pod pod-id command :timeout-seconds 10) "stdout")))
                 (and out (parse-integer out :junk-allowed t)))
             (error () nil))))
    (values (and pod-id (number-from '("nvidia-smi" "--query-gpu=memory.used" "--format=csv,noheader,nounits")))
            (and pod-id (number-from '("sh" "-c" "free -m | awk '/^Mem:/{print $3}'"))))))

(defun ctxtest-one (base api-key model pod-id target-tokens per-line)
  (let* ((seed (+ (unix-time) target-tokens))
         (codes (loop repeat 3 collect (format nil "~6,'0d" (random 1000000))))
         (needles (list (list "the first vault" (first codes) 0.05)
                        (list "the middle vault" (second codes) 0.50)
                        (list "the last vault" (third codes) 0.95)))
         (lines (floor target-tokens per-line))
         (question "List the three secret codes from the IMPORTANT lines, in the order they appeared, as: first=CODE middle=CODE last=CODE")
         (messages (list (obj "role" "user"
                              "content" (format nil "~a~%~a" (build-haystack lines seed needles) question))))
         (first-turn (chat-stream base api-key
                                  (obj "model" model "max_tokens" 2048 "temperature" 0
                                       "messages" (coerce messages 'vector))))
         (answer (getf first-turn :text))
         (found (count-if (lambda (code) (search code answer)) codes))
         (second-turn (chat-stream base api-key
                                   (obj "model" model "max_tokens" 512 "temperature" 0
                                        "messages"
                                        (vector (first messages)
                                                (obj "role" "assistant" "content" answer)
                                                (obj "role" "user"
                                                     "content" "Which of the three codes was for the middle vault? Reply with only the code.")))))
         ;; Recall answers are a few tokens long, too short to time. Decode speed at this depth
         ;; is measured on a longer reply that reuses the same conversation.
         (third-turn (chat-stream base api-key
                                  (obj "model" model "max_tokens" 600 "temperature" 0.7
                                       "messages"
                                       (vector (first messages)
                                               (obj "role" "assistant" "content" answer)
                                               (obj "role" "user"
                                                    "content" "In about 300 words, describe what kind of log this appears to be and how you would search it."))))))
    (multiple-value-bind (vram ram) (pod-memory pod-id)
      (list :target target-tokens
            :prompt-tokens (getf first-turn :prompt-tokens)
            :needles-found found
            :cold-read-seconds (getf first-turn :ttft)
            :decode-tps (getf third-turn :tps)
            :follow-up-seconds (getf second-turn :ttft)
            :follow-up-correct (and (search (second codes) (getf second-turn :text)) t)
            :vram-mib vram :ram-mib ram))))

(defun ctxtest (&key sizes)
  (call-with-engine
   (lambda (base api-key model pod-id)
     (let* ((engine (or (getf (read-state) :engine) (getenv "OQ_ENGINE" (getf (load-config) :engine))))
            (profile (load-engine engine))
            (sizes (or sizes (getf profile :ctxtest-sizes)))
            (per-line (tokens-per-line base api-key model))
            (results '()))
       (say "Engine ~a, model ~a. ~,1f tokens per filler line." engine model per-line)
       (dolist (size sizes)
         (say "Testing ~:d tokens ..." size)
         (let ((result (handler-case (ctxtest-one base api-key model pod-id size per-line)
                         (error (e)
                           (say "  failed: ~a" e)
                           (list :target size :error (princ-to-string e))))))
           (push result results)))
       (setf results (nreverse results))
       (print-table
        '("PROMPT TOKENS" "FACTS" "COLD READ" "DECODE" "FOLLOW-UP" "VRAM" "RAM")
        (loop for r in results
              collect (if (getf r :error)
                          (list (format nil "~:d" (getf r :target)) "FAILED" "-" "-" "-" "-" "-")
                          (list (format nil "~:d" (or (getf r :prompt-tokens) (getf r :target)))
                                (format nil "~d/3" (getf r :needles-found))
                                (format nil "~@[~,1fs~]" (getf r :cold-read-seconds))
                                (format nil "~@[~d tok/s~]" (and (getf r :decode-tps) (round (getf r :decode-tps))))
                                (format nil "~@[~,1fs~]~:[ (wrong)~;~]" (getf r :follow-up-seconds)
                                        (getf r :follow-up-correct))
                                (format nil "~@[~,1f GiB~]" (and (getf r :vram-mib) (/ (getf r :vram-mib) 1024.0)))
                                (format nil "~@[~,1f GiB~]" (and (getf r :ram-mib) (/ (getf r :ram-mib) 1024.0)))))))
       (let ((file (data-file (format nil "ctxtest-~a.sexp" engine))))
         (ensure-directories-exist file)
         (with-open-file (out file :direction :output :if-exists :supersede)
           (let ((*print-case* :downcase)) (prin1 (list :at (rfc3339 (get-universal-time)) :model model :results results) out)))
         (say "Saved to ~a" (namestring file)))
       (let ((ok (every (lambda (r) (and (not (getf r :error)) (eql (getf r :needles-found) 3))) results)))
         (say (if ok "Context test passed." "Context test FAILED: see the table."))
         ok)))))
