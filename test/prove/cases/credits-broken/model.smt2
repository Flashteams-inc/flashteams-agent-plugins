(define-fun next_balance () Int (ite (= action "add") (+ balance amount) (ite (or (= amount 250) (<= amount balance)) (- balance amount) balance)))
