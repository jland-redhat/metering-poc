/* AI Metering Service PoC — manage page.
 *
 * Talks to this app's /api/service/* and /api/converter/* proxies (the app
 * injects X-Tenant). All costs are Budget Units (BU).
 */

const $ = (sel) => document.querySelector(sel);

async function api(method, path, body) {
  const opts = { method, headers: { "content-type": "application/json" } };
  if (body !== undefined) opts.body = JSON.stringify(body);
  const resp = await fetch(path, opts);
  if (!resp.ok) {
    let detail = "";
    try { detail = (await resp.json()).error || ""; } catch (_) { /* ignore */ }
    throw new Error(`${resp.status} ${resp.statusText} ${detail}`);
  }
  if (resp.status === 204) return null;
  return resp.json();
}

function banner(msg, ok = false) {
  const el = $("#banner");
  el.textContent = msg;
  el.classList.toggle("ok", ok);
  el.classList.toggle("err", !ok);
  el.hidden = !msg;
}
const status = (sel, msg, ok) => {
  const el = $(sel);
  el.textContent = msg;
  el.className = `status ${ok ? "ok" : "err"}`;
};

function fmt(n) {
  if (n === null || n === undefined) return "—";
  if (typeof n !== "number") return n;
  return n.toLocaleString(undefined, { maximumFractionDigits: 2 });
}

/* ------------------------------------------------------------------ rates */

async function loadRates() {
  const listing = await api("GET", "/api/service/rates");
  const wrap = $("#rate-list");
  wrap.innerHTML = "";
  for (const rate of listing.items || []) {
    const { metadata, spec } = rate;
    const table = document.createElement("table");
    const rows = (spec.items || []).map((item) => {
      const costs = Object.entries(item.costs || {})
        .map(([k, v]) => `<code>${k}</code> ${fmt(v)}`).join(", ");
      return `<tr><td><code>${JSON.stringify(item.resource || {})}</code></td><td>${costs}</td></tr>`;
    }).join("");
    table.innerHTML = `
      <thead><tr><th colspan="2">${spec.name}
        <span class="meta">(${metadata.id.slice(0, 8)})</span></th></tr></thead>
      <tbody>${rows}</tbody>`;
    wrap.appendChild(table);
  }
}

async function createRate() {
  const body = {
    name: $("#rate-name").value.trim(),
    items: [{
      resource: { model: $("#rate-model").value.trim() },
      costs: {
        input_tokens: Number($("#rate-input").value),
        output_tokens: Number($("#rate-output").value),
      },
    }],
  };
  if (!body.name || !body.items[0].resource.model) {
    banner("rate name and model are required"); return;
  }
  try {
    await api("POST", "/api/service/rates", body);
    banner(`rate ${body.name} created`, true);
    await loadRates();
    await loadPolicyRefs();
  } catch (err) { banner(`create rate: ${err.message}`); }
}

async function searchCatalog() {
  const model = $("#catalog-model").value.trim();
  const params = new URLSearchParams();
  if (model) params.set("model", model);
  const listing = await api("GET", `/api/service/catalog-rates?${params}`);
  const wrap = $("#catalog-results");
  wrap.innerHTML = "";
  const table = document.createElement("table");
  table.innerHTML = `
    <thead><tr><th>Resource</th><th>Costs (BU)</th><th></th></tr></thead>
    <tbody>${(listing.items || []).map((entry, i) => {
      const spec = entry.spec || entry;
      const costs = Object.entries(spec.costs || {})
        .map(([k, v]) => `<code>${k}</code> ${fmt(v)}`).join(", ");
      return `<tr><td><code>${JSON.stringify(spec.resource || {})}</code></td>
        <td>${costs}</td>
        <td><button data-i="${i}" class="catalog-copy secondary">Copy as rate</button></td></tr>`;
    }).join("")}</tbody>`;
  wrap.appendChild(table);
  table.querySelectorAll(".catalog-copy").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const entry = (listing.items || [])[Number(btn.dataset.i)];
      const spec = entry.spec || entry;
      const name = prompt("New rate name", `catalog-${(spec.resource || {}).model || "rate"}`);
      if (!name) return;
      try {
        await api("POST", "/api/service/rates", { name, items: [spec] });
        banner(`rate ${name} created from catalog`, true);
        await loadRates();
        await loadPolicyRefs();
      } catch (err) { banner(`copy catalog rate: ${err.message}`); }
    });
  });
}

/* ---------------------------------------------------------------- budgets */

async function loadBudgets() {
  const listing = await api("GET", "/api/service/utilization");
  const tbody = $("#budget-table tbody");
  tbody.innerHTML = "";
  for (const row of listing.items || []) {
    const tr = document.createElement("tr");
    const exhaustion = row.projected_exhaustion
      ? new Date(row.projected_exhaustion).toISOString().slice(0, 10) : "—";
    const period = row.period
      ? `${String(row.period.start).slice(0, 10)} → ${String(row.period.end).slice(0, 10)}` : "—";
    tr.innerHTML = `
      <td>${row.budget_name}</td>
      <td class="meta">${period}</td>
      <td><input class="limit-input" data-id="${row.budget_id}" type="number"
        value="${row.limit}" style="width:90px"></td>
      <td>${fmt(row.opening)}</td>
      <td>${fmt(row.spent)}</td>
      <td class="${row.remaining < 0 ? "err-text" : ""}">${fmt(row.remaining)}</td>
      <td>${fmt(row.overage)}</td>
      <td>${fmt(row.burn_rate)}<br><span class="meta">→ ${exhaustion}</span></td>
      <td><button class="limit-save">Set</button></td>`;
    tr.querySelector(".limit-save").addEventListener("click", async () => {
      const input = tr.querySelector(".limit-input");
      try {
        // GET returns the full object (metadata/spec/status); PUT expects the
        // spec fields at top level, so send .spec back, not the wrapper.
        const budget = await api("GET", `/api/service/budgets/${row.budget_id}`);
        const spec = budget.spec || budget;
        spec.limit = Number(input.value);
        await api("PUT", `/api/service/budgets/${row.budget_id}`, spec);
        banner(`budget ${row.budget_name} limit set to ${input.value} BU`, true);
        await loadBudgets();
      } catch (err) { banner(`set limit: ${err.message}`); }
    });
    tbody.appendChild(tr);
  }
}

async function createBudget() {
  const body = {
    name: $("#budget-name").value.trim(),
    limit: Number($("#budget-limit").value),
    period_start: new Date().toISOString(),
    period_duration: $("#budget-duration").value.trim() || "P1M",
    renewal_type: "drain",
  };
  if (!body.name || !body.limit) { banner("budget name and limit are required"); return; }
  try {
    await api("POST", "/api/service/budgets", body);
    banner(`budget ${body.name} created`, true);
    await loadBudgets();
    await loadPolicyRefs();
  } catch (err) { banner(`create budget: ${err.message}`); }
}

/* --------------------------------------------------------------- policies */

async function loadPolicyRefs() {
  const [budgets, rates] = await Promise.all([
    api("GET", "/api/service/budgets"),
    api("GET", "/api/service/rates"),
  ]);
  const fill = (sel, items, key) => {
    const select = $(sel);
    const current = select.value;
    select.innerHTML = (items || []).map((r) =>
      `<option value="${r.spec[key]}">${r.spec[key]}</option>`).join("");
    if ([...select.options].some((o) => o.value === current)) select.value = current;
  };
  fill("#policy-budget", budgets.items, "name");
  fill("#policy-rate", rates.items, "name");
}

async function loadPolicies() {
  const listing = await api("GET", "/api/service/budget_policies");
  const wrap = $("#policy-list");
  wrap.innerHTML = "";
  const table = document.createElement("table");
  table.innerHTML = `
    <thead><tr><th>Budget</th><th>Rate</th><th>Subjects</th><th>Overage</th><th></th></tr></thead>
    <tbody>${(listing.items || []).map((p) => {
      const spec = p.spec;
      const subjects = (spec.subjects || [])
        .map((s) => `${s.kind}:${s.name}`).join(", ");
      const overage = spec.overage ? "soft" : "hard";
      return `<tr><td>${spec.budget_ref}</td><td>${spec.rate_ref}</td>
        <td>${subjects}</td><td>${overage}</td>
        <td><button class="policy-delete secondary" data-id="${p.metadata.id}">Delete</button></td></tr>`;
    }).join("")}</tbody>`;
  wrap.appendChild(table);
  table.querySelectorAll(".policy-delete").forEach((btn) => {
    btn.addEventListener("click", async () => {
      try {
        await api("DELETE", `/api/service/budget_policies/${btn.dataset.id}`);
        banner("policy deleted", true);
        await loadPolicies();
      } catch (err) { banner(`delete policy: ${err.message}`); }
    });
  });
}

async function createPolicy() {
  const body = {
    budget_ref: $("#policy-budget").value,
    rate_ref: $("#policy-rate").value,
    subjects: [{
      kind: $("#policy-kind").value,
      name: $("#policy-subject").value.trim(),
    }],
    deduct_overage: false,
  };
  if ($("#policy-soft").checked) body.overage = {};
  if (!body.subjects[0].name) { banner("subject name is required"); return; }
  try {
    await api("POST", "/api/service/budget_policies", body);
    banner("policy created", true);
    await loadPolicies();
  } catch (err) { banner(`create policy: ${err.message}`); }
}

/* ----------------------------------------------------------- enforcement */

async function loadEnforcement() {
  const state = await api("GET", "/api/converter/enforcement");
  $("#enforce").checked = state.enforce;
}

async function setEnforcement(on) {
  try {
    const state = await api("POST", "/api/converter/enforcement", { enforce: on });
    $("#enforce").checked = state.enforce;
    status("#enforce-status", state.enforce ? "blocking over budget" : "metering only", true);
  } catch (err) {
    $("#enforce").checked = !on;
    status("#enforce-status", `toggle failed: ${err.message}`, false);
  }
}

async function checkAdmission() {
  const user = $("#admit-user").value.trim();
  if (!user) { banner("user is required"); return; }
  try {
    const state = await api("GET", `/api/converter/admission-state?user=${encodeURIComponent(user)}`);
    const flags = Object.entries(state.flags || {})
      .map(([k, v]) => `<div><code>${k}</code> → <strong>${v}</strong></div>`).join("");
    const count = Object.keys(state.flags || {}).length;
    $("#admit-result").innerHTML = count
      ? `<p>Folded state: <strong>${state.folded}</strong> (${count} flag keys)</p>${flags}`
      : `<p>No admission flags for <code>${user}</code> — no budget governs this user yet ` +
        `(flags appear after the first accounted event settles).</p>`;
  } catch (err) {
    $("#admit-result").innerHTML = `<p class="err-text">admission check failed: ${err.message}</p>`;
  }
}

/* ------------------------------------------------------------------ init */

document.addEventListener("DOMContentLoaded", () => {
  $("#rate-create").addEventListener("click", createRate);
  $("#catalog-search").addEventListener("click", searchCatalog);
  $("#budget-create").addEventListener("click", createBudget);
  $("#policy-create").addEventListener("click", createPolicy);
  $("#enforce").addEventListener("change", (e) => setEnforcement(e.target.checked));
  $("#admit-check").addEventListener("click", checkAdmission);

  Promise.all([
    loadRates(), loadBudgets(), loadPolicies(), loadPolicyRefs(), loadEnforcement(),
  ]).catch((err) => banner(err.message));
});
