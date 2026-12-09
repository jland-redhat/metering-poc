/* AI Metering Service PoC — usage dashboard. */

const $ = (sel) => document.querySelector(sel);

function banner(msg, ok = false) {
  const el = $("#banner");
  el.textContent = msg;
  el.classList.toggle("ok", ok);
  el.classList.toggle("err", !ok);
  el.hidden = !msg;
}

function fmt(n) {
  if (n === null || n === undefined) return "—";
  if (typeof n !== "number") return n;
  return n.toLocaleString(undefined, { maximumFractionDigits: 2 });
}

async function refresh() {
  const params = new URLSearchParams();
  // Relative ranges exclude the current day in this build (upper bound is
  // exclusive at today's midnight — see docs/adr-gap-analysis.md), so every
  // preset is translated to range=custom with to = tomorrow.
  const spanDays = { "24h": 2, "7d": 8, "30d": 31, "90d": 91, mtd: 90 };
  const range = $("#range").value;
  const from = new Date(Date.now() - (spanDays[range] - 1) * 86400000);
  params.set("range", "custom");
  params.set("from", from.toISOString().slice(0, 10));
  const to = new Date(Date.now() + 86400000);
  params.set("to", to.toISOString().slice(0, 10));
  if ($("#group-by").value) params.set("group_by", $("#group-by").value);
  if ($("#granularity").value !== "total") params.set("granularity", $("#granularity").value);
  const user = $("#user-filter").value.trim();
  if (user) params.set("user", user);

  let result;
  try {
    const resp = await fetch(`/api/service/usage?${params}`);
    if (!resp.ok) throw new Error(`${resp.status} ${await resp.text()}`);
    result = await resp.json();
  } catch (err) {
    banner(`usage query failed: ${err.message}`);
    return;
  }
  banner("");

  const tbody = $("#usage-table tbody");
  tbody.innerHTML = "";
  for (const row of result.data || []) {
    const tr = document.createElement("tr");
    const usage = Object.entries(row.usage || {})
      .map(([k, v]) => `${k}: ${fmt(v)}`).join(", ");
    tr.innerHTML = `
      <td>${row.bucket || "—"}</td>
      <td><code>${JSON.stringify(row.dimensions || {})}</code></td>
      <td>${fmt(row.requests)}</td>
      <td>${usage}</td>
      <td>${fmt(row.bu_cost)}</td>`;
    tbody.appendChild(tr);
  }
  $("#usage-meta").textContent =
    `${result.total ?? (result.data || []).length} group(s)` +
    `${result.range ? `, ${result.range.from} → ${result.range.to}` : ""}`;
}

document.addEventListener("DOMContentLoaded", () => {
  $("#refresh").addEventListener("click", refresh);
  refresh();
});
