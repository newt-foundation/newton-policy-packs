package vaultsfyi_chainalysis_gate

import future.keywords

# Composite policy: gate a vault deposit on BOTH vaultsfyi's risk envelope
# AND chainalysis's sanctions screening. One NewtonPolicy, two PolicyData
# oracles (reused from the published packs — no new WASM build).
#
# Namespacing conventions this composite relies on:
#   - WASM outputs:  data.wasm.<short-pack-id>.<field>          (Phase 0 — wrapOutput)
#   - Curator params: data.params.params.<short-pack-id>.<field> (Phase 1.5 — manifest)
#
# Both halves are namespaced by SHORT pack id ("vaultsfyi", "chainalysis"),
# so the two oracles' outputs never collide even though, e.g., vaultsfyi
# emits `risk_score` as a number and chainalysis emits it as a string.
#
# Why params live under a DOUBLED `params`: the AVS injects the on-chain
# `policyParams` blob verbatim as `data.params` with NO manifest unwrap. The
# blob is the composite manifest envelope `{_manifest, modules, params}`, so a
# curator param authored under `params.<shortId>` is read on-chain at
# `data.params.params.<shortId>`. Reading `data.params.<shortId>` (single
# `params`) yields undefined -> every threshold compares against undefined ->
# no deny fires -> the gate fails OPEN. This doubled path is the fix.

default allow := false

# vaultsfyi oracle slice + its params slice
vf := data.wasm.vaultsfyi
vfp := data.params.params.vaultsfyi

# chainalysis oracle slice + its params slice
ca := data.wasm.chainalysis
cap := data.params.params.chainalysis

# ---------------------------------------------------------------------------
# vaultsfyi deny rules (copied from vaultsfyi/policy.rego, params re-namespaced
# from flat `data.params` to `data.params.params.vaultsfyi`)
# ---------------------------------------------------------------------------

deny contains "vaultsfyi:apy_spike" if vf.apy_z_score > vfp.apy_z_max

deny contains "vaultsfyi:tvl_drawdown_24h" if vf.tvl_drawdown_24h_pct > vfp.tvl_drawdown_24h_max_pct

deny contains "vaultsfyi:tvl_drawdown_7d" if vf.tvl_drawdown_7d_pct > vfp.tvl_drawdown_7d_max_pct

deny contains "vaultsfyi:risk_below_floor" if {
	vf.risk_score != null
	vf.risk_score < vfp.risk_score_floor
}

deny contains "vaultsfyi:critical_flag" if {
	vf.has_critical_flag
	vfp.deny_on_critical_flag
}

deny contains "vaultsfyi:corrupted" if {
	vf.is_corrupted
	vfp.deny_on_corrupted
}

deny contains "vaultsfyi:allocation_changed" if {
	vf.allocation_changed_since_last
	vfp.deny_on_allocation_change
}

# ---------------------------------------------------------------------------
# chainalysis deny rules (copied from chainalysis/policy.rego, params
# re-namespaced to `data.params.params.chainalysis`)
# ---------------------------------------------------------------------------

deny contains "chainalysis:sanctioned" if {
	cap.deny_on_sanctioned
	ca.sanctioned
}

deny contains "chainalysis:high_risk" if {
	cap.deny_on_high_risk_category
	ca.is_high_risk
}

# Without a screening result, is_high_risk is false and risk_categories is empty. A
# result without a known risk level is not a usable one.
deny contains "chainalysis:screening_unavailable" if {
	screening_required
	not screening_ok
}

screening_ok if {
	ca.screening_available == true
	is_string(ca.risk_score)
	lower(ca.risk_score) in {"low", "medium", "high", "severe"}
}

screening_required if cap.deny_on_high_risk_category

screening_required if count(cap.risk_categories_blocklist) > 0

deny contains "chainalysis:risk_category_blocklisted" if {
	some cat in ca.risk_categories
	cat in cap.risk_categories_blocklist
}

# ---------------------------------------------------------------------------
# allow: fail-closed. Requires BOTH oracles to be well-formed AND zero denies.
#
# The well-formedness probes (is_number / is_boolean / is_array) are what make
# the composite fail closed: an oracle error payload like
# `{"vaultsfyi": {"error": "..."}}` leaves the numeric fields undefined, so the
# probe fails and `allow` stays at its `default false` — even though no deny
# rule fired against the missing data. This mirrors each pack's standalone
# `allow if { ... }` structure.
#
# `risk_score` is null when the provider has no score, so `risk_score_ok` accepts
# null only with the floor off (0). Rego orders a string above every number, so "5"
# would pass a floor of 80.
#
# The params get the same probes: a missing threshold leaves its deny rule undefined.
# ---------------------------------------------------------------------------

allow if {
	# neither oracle reported an error. Today's policy.js only ever returns
	# `{ "<pack>": { "error": "..." } }` on a thrown error (so the
	# well-formedness probes below would already fail), but guarding the
	# `error` key explicitly makes the invariant robust against a future
	# oracle that emits a partial payload alongside an error field.
	not vf.error
	not ca.error

	# vaultsfyi well-formed
	is_number(vf.apy_z_score)
	is_number(vf.tvl_drawdown_24h_pct)
	is_number(vf.tvl_drawdown_7d_pct)
	is_boolean(vf.has_critical_flag)
	is_boolean(vf.is_corrupted)
	is_boolean(vf.allocation_changed_since_last)
	risk_score_ok

	# chainalysis well-formed
	is_boolean(ca.sanctioned)
	is_boolean(ca.is_high_risk)
	is_array(ca.risk_categories)

	# params well-formed
	is_number(vfp.apy_z_max)
	is_number(vfp.tvl_drawdown_24h_max_pct)
	is_number(vfp.tvl_drawdown_7d_max_pct)
	is_number(vfp.risk_score_floor)
	is_boolean(vfp.deny_on_critical_flag)
	is_boolean(vfp.deny_on_corrupted)
	is_boolean(vfp.deny_on_allocation_change)
	is_boolean(cap.deny_on_sanctioned)
	is_boolean(cap.deny_on_high_risk_category)
	is_array(cap.risk_categories_blocklist)

	# no deny across either namespace
	count(deny) == 0
}

risk_score_ok if {
	vf.risk_score == null
	vfp.risk_score_floor == 0
}

risk_score_ok if {
	is_number(vf.risk_score)
	vf.risk_score >= 0
	vf.risk_score <= 100
}
