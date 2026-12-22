(asdf:defsystem "one-click-qwen"
  :description "Rent an RTX 5090, put an abliterated Qwen4-35B-A3B on it, and give it back."
  :author "Nathan Barlow"
  :license "Apache-2.0"
  :version "0.1.0"
  :depends-on ("clingon" "dexador" "com.inuoe.jzon" "cl-base64" "flexi-streams" "uiop")
  :pathname "src/"
  :serial t
  :components ((:file "package")
               (:file "util")
               (:file "config")
               (:file "runpod")
               (:file "engines")
               (:file "find")
               (:file "ssh")
               (:file "session")
               (:file "probe")
               (:file "opencode")
               (:file "cli"))
  :build-operation "program-op"
  :build-pathname "../bin/oq"
  :entry-point "oq:toplevel"
  :in-order-to ((asdf:test-op (asdf:test-op "one-click-qwen/tests"))))

(asdf:defsystem "one-click-qwen/tests"
  :depends-on ("one-click-qwen" "fiveam")
  :pathname "tests/"
  :serial t
  :components ((:file "tests"))
  :perform (asdf:test-op (op c)
             (unless (uiop:symbol-call :fiveam :run! (uiop:find-symbol* :oq :oq/tests))
               (error "tests failed"))))
