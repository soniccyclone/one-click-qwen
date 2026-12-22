(in-package :oq)

;;; The tool has its own SSH key pair. The public half goes to the pod in its environment;
;;; nothing has to be registered in the RunPod console.

(defun ssh-key-path () (secret-path "id_ed25519"))

(defun ensure-ssh-key ()
  "Create the key pair on first use. Returns the public key line."
  (let ((key (ssh-key-path)))
    (unless (probe-file key)
      (ensure-directories-exist key)
      (uiop:run-program (list "ssh-keygen" "-q" "-t" "ed25519" "-N" "" "-C" "one-click-qwen"
                              "-f" (namestring key))))
    (string-trim '(#\Newline #\Space) (read-file (format nil "~a.pub" (namestring key))))))

(defun known-hosts-path () (data-file "known_hosts"))

(defun write-known-host (host port host-key-line)
  "Trust exactly the host key the pod reported through RunPod's API."
  (let ((fields (uiop:split-string (string-trim '(#\Newline #\Space) host-key-line) :separator " ")))
    (write-private-file (known-hosts-path)
                        (format nil "[~a]:~a ~a ~a~%" host port (first fields) (second fields)))))

(defun tunnel-command (host port local-port remote-port &key (bind "127.0.0.1") strict)
  (list "ssh" "-N"
        "-i" (namestring (ssh-key-path))
        "-p" (princ-to-string port)
        "-o" "BatchMode=yes"
        "-o" "ExitOnForwardFailure=yes"
        "-o" "ServerAliveInterval=15"
        "-o" "ServerAliveCountMax=4"
        "-o" "ConnectTimeout=15"
        "-o" (format nil "UserKnownHostsFile=~a" (if strict (namestring (known-hosts-path)) "/dev/null"))
        "-o" (format nil "StrictHostKeyChecking=~a" (if strict "yes" "no"))
        "-o" "LogLevel=ERROR"
        "-L" (format nil "~a:~a:127.0.0.1:~a" bind local-port remote-port)
        ;; root on a real pod; OQ_SSH_USER exists so the flow can be rehearsed against a local sshd.
        (format nil "~a@~a" (getenv "OQ_SSH_USER" "root") host)))

(defun start-tunnel (host port local-port remote-port &key (bind "127.0.0.1") strict)
  (uiop:launch-program (tunnel-command host port local-port remote-port :bind bind :strict strict)
                       :output nil :error-output nil :input nil))

(defun stop-tunnel (process)
  (when (and process (uiop:process-alive-p process))
    (uiop:terminate-process process)
    (ignore-errors (uiop:wait-process process))))

(defun pod-ssh-endpoint (pod)
  "Host and port of the pod's own sshd, or NIL while RunPod has not published port 22 yet."
  (let ((host (jget pod "ssh" "direct" "host"))
        (port (jget pod "ssh" "direct" "port")))
    (if (and host port)
        (values host port)
        (loop for mapping across (or (jget pod "runtime" "ports") #())
              when (and (eql (jget mapping "private") 22) (jget mapping "public") (jget mapping "ip"))
                do (return (values (jget mapping "ip") (jget mapping "public")))))))
