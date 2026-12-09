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
  renderChart(result);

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

/* ------------------------------------------------------------------ chart
 * Single series (BU cost) — sequential blue on validated tokens, no legend.
 * Columns for time buckets; ranked horizontal bars for a group comparison
 * under granularity=total. Tooltips on every mark; the table below is the
 * text/table view.
 */

function renderChart(result) {
  const wrap = document.getElementById("usage-chart");
  const title = document.getElementById("chart-title");
  const tooltip = document.getElementById("chart-tooltip");
  const fig = document.getElementById("usage-chart-wrap");
  const data = result.data || [];
  wrap.innerHTML = "";
  if (!data.length) { title.textContent = "no usage in window"; return; }

  const granularity = document.getElementById("granularity").value;
  const grouped = document.getElementById("group-by").value;
  const timeBuckets = granularity !== "total" && data.every((r) => r.bucket);
  const max = Math.max(...data.map((r) => r.bu_cost), 1);

  const showTip = (ev, row, label) => {
    const usage = Object.entries(row.usage || {})
      .map(([k, v]) => `${k}: ${fmt(v)}`).join(", ");
    tooltip.hidden = false;
    tooltip.innerHTML = `<strong>${label}</strong><br>${fmt(row.bu_cost)} BU · ` +
      `${row.requests} request${row.requests === 1 ? "" : "s"}` +
      (usage ? `<br>${usage}` : "");
    const rect = fig.getBoundingClientRect();
    tooltip.style.left = `${ev.clientX - rect.left + 12}px`;
    tooltip.style.top = `${ev.clientY - rect.top - 12}px`;
  };
  const hideTip = () => { tooltip.hidden = true; };

  const NS = "http://www.w3.org/2000/svg";
  const el = (name, attrs) => {
    const node = document.createElementNS(NS, name);
    for (const [k, v] of Object.entries(attrs)) node.setAttribute(k, v);
    return node;
  };
  const niceTicks = (maxValue) => {
    const step = Math.pow(10, Math.floor(Math.log10(maxValue))) / 2 || 1;
    const top = Math.ceil(maxValue / step) * step;
    const ticks = [];
    for (let v = 0; v <= top + 1e-9; v += step) ticks.push(v);
    return { top, ticks };
  };

  let svg, labelOf;
  const W = 720, PAD = 28;

  if (timeBuckets) {
    // Columns: one per bucket, <=24px thick, 4px rounded cap, square base.
    title.textContent = `BU cost per ${granularity}`;
    labelOf = (r) => r.bucket;
    const H = 220, plotH = H - PAD - 18, plotW = W - 56;
    const { top, ticks } = niceTicks(max);
    svg = el("svg", { viewBox: `0 0 ${W} ${H}` });
    ticks.forEach((t) => {
      const y = 18 + plotH - (t / top) * plotH;
      svg.appendChild(el("line", { class: "grid", x1: 56, x2: 56 + plotW, y1: y, y2: y }));
      const txt = el("text", { class: "tick-num", x: 50, y: y + 4, "text-anchor": "end" });
      txt.textContent = t.toLocaleString();
      svg.appendChild(txt);
    });
    const band = plotW / data.length;
    const barW = Math.min(24, band - 2);
    data.forEach((row, i) => {
      const h = (row.bu_cost / top) * plotH;
      const x = 56 + i * band + (band - barW) / 2;
      const y = 18 + plotH - h;
      // rounded top only: path with 4px corner radius at the data end
      const r = Math.min(4, barW / 2, h);
      const d = `M${x},${18 + plotH} V${y + r} Q${x},${y} ${x + r},${y} ` +
        `H${x + barW - r} Q${x + barW},${y} ${x + barW},${y + r} V${18 + plotH} Z`;
      const bar = el("path", { class: "bar", d });
      bar.addEventListener("mousemove", (ev) => showTip(ev, row, row.bucket));
      bar.addEventListener("mouseleave", hideTip);
      svg.appendChild(bar);
      if (data.length <= 16) {
        const lbl = el("text", { x: 56 + i * band + band / 2, y: H - 4, "text-anchor": "middle" });
        lbl.textContent = String(row.bucket).slice(5, 10); // MM-DD or MM-DDTHH
        svg.appendChild(lbl);
      }
    });
    svg.appendChild(el("line", { class: "axis", x1: 56, x2: 56 + plotW, y1: 18 + plotH, y2: 18 + plotH }));
  } else {
    // Ranked horizontal bars: group comparison, one hue, largest first.
    const dim = (result.group_by || []).join(", ");
    title.textContent = dim ? `BU cost by ${dim} (ranked)` : "BU cost";
    const rows = [...data].sort((a, b) => b.bu_cost - a.bu_cost).slice(0, 12);
    const rowH = 26, labelW = 220, barMax = W - labelW - 90;
    const H = rows.length * rowH + 8;
    svg = el("svg", { viewBox: `0 0 ${W} ${H}` });
    rows.forEach((row, i) => {
      const label = Object.values(row.dimensions || {}).join(" · ") || "(totals)";
      labelOf = label;
      const y = i * rowH + 6, barH = 16;
      const w = Math.max((row.bu_cost / max) * barMax, row.bu_cost > 0 ? 2 : 0);
      const r = Math.min(4, barH / 2, w);
      const d = `M${labelW},${y} H${labelW + w - r} Q${labelW + w},${y} ` +
        `${labelW + w},${y + r} V${y + barH - r} Q${labelW + w},${y + barH} ` +
        `${labelW + w - r},${y + barH} H${labelW} Z`;
      const bar = el("path", { class: "bar", d });
      bar.addEventListener("mousemove", (ev) => showTip(ev, row, label));
      bar.addEventListener("mouseleave", hideTip);
      svg.appendChild(bar);
      const name = el("text", { x: labelW - 8, y: y + barH - 4, "text-anchor": "end" });
      name.textContent = label.length > 34 ? `${label.slice(0, 33)}…` : label;
      svg.appendChild(name);
      const val = el("text", { class: "tick-num", x: labelW + w + 8, y: y + barH - 4 });
      val.textContent = fmt(row.bu_cost); // value at the tip
      val.setAttribute("fill", "var(--text-primary)");
      svg.appendChild(val);
    });
  }
  wrap.appendChild(svg);
  svg.addEventListener("mouseleave", hideTip);
}
