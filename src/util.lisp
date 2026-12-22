(in-package :oq)

;;; Small helpers shared by everything else.

(define-condition oq-error (error)
  ((message :initarg :message :reader oq-error-message))
  (:report (lambda (c s) (write-string (oq-error-message c) s)))
  (:documentation "An error whose message is meant for the person at the terminal."))

(defun fail (control &rest args)
  (error 'oq-error :message (apply #'format nil control args)))

(defun say (control &rest args)
  (apply #'format t control args)
  (terpri)
  (finish-output))

(defun obj (&rest plist)
  "A JSON object from alternating string keys and values. A value of :omit drops the key."
  (let ((h (make-hash-table :test 'equal)))
    (loop for (k v) on plist by #'cddr
          unless (eq v :omit) do (setf (gethash k h) v))
    h))

(defun jget (json &rest path)
  "Walk PATH (strings for object keys, integers for array indexes) through parsed JSON.
Returns NIL when any step is missing or JSON null."
  (dolist (step path json)
    (setf json
          (cond ((and (hash-table-p json) (stringp step)) (gethash step json))
                ((and (vectorp json) (not (stringp json)) (integerp step) (< step (length json)))
                 (aref json step))
                (t nil)))
    (when (or (null json) (eq json 'null))
      (return nil))))

(defun to-json (value &key pretty)
  (jzon:stringify value :pretty pretty))

(defun from-json (string)
  (jzon:parse string))

(defun getenv (name &optional default)
  (let ((v (uiop:getenv name)))
    (if (and v (plusp (length v))) v default)))

(defun rfc3339 (universal-time)
  (multiple-value-bind (s mi h d mo y) (decode-universal-time universal-time 0)
    (format nil "~4,'0d-~2,'0d-~2,'0dT~2,'0d:~2,'0d:~2,'0dZ" y mo d h mi s)))

(defun parse-rfc3339 (string)
  "Universal time for timestamps like 2026-03-13T20:00:00Z; fractional seconds and offsets other than Z are ignored."
  (when (and (stringp string) (>= (length string) 19))
    (flet ((int (a b) (parse-integer string :start a :end b)))
      (ignore-errors
       (encode-universal-time (int 17 19) (int 14 16) (int 11 13)
                              (int 8 10) (int 5 7) (int 0 4) 0)))))

(defun unix-time (&optional (universal-time (get-universal-time)))
  (- universal-time (encode-universal-time 0 0 0 1 1 1970 0)))

(defun elapsed-since (real-time-start)
  "Seconds, as a float, since a value of GET-INTERNAL-REAL-TIME."
  (/ (- (get-internal-real-time) real-time-start) (float internal-time-units-per-second 1d0)))

(defun duration-string (seconds)
  (let ((s (round seconds)))
    (cond ((< s 60) (format nil "~ds" s))
          ((< s 3600) (format nil "~dm~2,'0ds" (floor s 60) (mod s 60)))
          (t (format nil "~dh~2,'0dm" (floor s 3600) (floor (mod s 3600) 60))))))

(defun print-table (headers rows)
  "Print ROWS (lists of strings) under HEADERS in aligned columns."
  (let* ((all (cons headers rows))
         (widths (loop for i below (length headers)
                       collect (loop for row in all maximize (length (princ-to-string (nth i row)))))))
    (dolist (row all)
      (loop for cell in row for w in widths for first = t then nil
            do (format t "~:[  ~;~]~va" first w cell))
      (terpri))
    (finish-output)))

(defun random-hex (bytes)
  "BYTES random bytes from the kernel, as lowercase hex."
  (with-open-file (in "/dev/urandom" :element-type '(unsigned-byte 8))
    (with-output-to-string (out)
      (dotimes (i bytes) (format out "~(~2,'0x~)" (read-byte in))))))

(defun read-file (path)
  (uiop:read-file-string path))

(defun write-private-file (path string)
  "Write STRING to PATH readable by the owner only."
  (ensure-directories-exist path)
  (with-open-file (out path :direction :output :if-exists :supersede)
    (write-string string out))
  (uiop:run-program (list "chmod" "600" (namestring path)))
  (when (search "/secrets/" (namestring path))
    (uiop:run-program (list "chmod" "700" (directory-namestring path))))
  path)

(defun base64 (string)
  (cl-base64:string-to-base64-string string))
