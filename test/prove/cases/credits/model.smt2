(define-fun next_balance () Int (ite (= action "add") (+ balance amount) (ite (<= amount balance) (- balance amount) balance)))
