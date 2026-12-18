/* sim/js/views/theme_toggle.js — Shared Golden/Dark/Light theme switcher matching sim_v2.js */
(function () {
  const order = ["golden", "dark", "light"];
  const labels = { golden: "✨ Golden", dark: "🌙 Dark", light: "☀️ Light" };
  const btn = document.getElementById("themeBtn");
  if (!btn) return;

  let cur = localStorage.getItem("conv_sim_theme") || "golden";
  function apply(t) {
    cur = order.includes(t) ? t : "golden";
    document.documentElement.setAttribute("data-theme", cur);
    btn.textContent = labels[cur];
    localStorage.setItem("conv_sim_theme", cur);
  }
  btn.addEventListener("click", () => apply(order[(order.indexOf(cur) + 1) % order.length]));
  apply(cur);
})();
