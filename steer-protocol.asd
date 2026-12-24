(defsystem "steer-protocol"
  :version "0.5.0"
  :description "CLOS rules/skills steering protocol for cl-stack (not A2A agent-skill)"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ("llm-protocol" (:version "yaml-protocol" "0.2.1")
               (:version "process-protocol" "0.4.2")
               (:version "process-backend-uiop" "0.3.5")
               (:version "xml-protocol" "0.2.0")
               (:version "sexp-protocol" "0.7.0")
               (:version "cl-stack-pathlib" "0.14.11"))
  :serial t
  :pathname "src"
  :components ((:file "package")
               (:file "conditions")
               (:file "protocol")
               (:file "skill")
               (:file "store")
               (:file "instructions")
               (:file "prompt"))
  :in-order-to ((test-op (test-op "steer-protocol/tests"))))

(defsystem "steer-protocol/tests"
  :depends-on ("steer-protocol" (:version "process-protocol" "0.4.2")
               (:version "rove" "0.15.1") (:version "rove-fixtures" "0.1.2"))
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "protocol-test")
               (:file "restarts-test")
               (:file "skill-test")
               (:file "frontmatter-test")
               (:file "store-test")
               (:file "instructions-test")
               (:file "prompt-test"))
  :perform (test-op (o c)
             (unless (symbol-call :rove :run c)
               (error "tests failed for ~A" (component-name c)))))
