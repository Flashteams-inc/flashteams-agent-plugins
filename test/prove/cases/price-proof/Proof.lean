import Goal

theorem rule_holds : Goal := by
  intro amount coupon member h0 h1
  unfold price
  cases member <;> simp <;> omega
