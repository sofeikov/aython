// Interactive reader: example picker driving the three panes.
// Data comes from data/examples.json, generated from repo sources at build time.
(function () {
  var mount = document.getElementById("reader");
  if (!mount) return;
  var select = document.getElementById("example");
  var py = document.getElementById("pane-python");
  var asm = document.getElementById("pane-asm");
  var helpers = document.getElementById("pane-helpers");
  function esc(s) { return s; }
  function show(ex) {
    py.innerHTML = ex.python;
    asm.innerHTML = ex.asm;
    helpers.innerHTML = ex.helpers.map(function (h) {
      return '<div class="helper"><h3>' + h.name + '</h3>' + h.code + "</div>";
    }).join("");
  }
  fetch(typeof DATA_URL !== "undefined" ? DATA_URL : "data/examples.json").then(function (r) { return r.json(); }).then(function (data) {
    data.examples.forEach(function (ex, i) {
      var opt = document.createElement("option");
      opt.value = i;
      opt.textContent = ex.name;
      select.appendChild(opt);
    });
    select.addEventListener("change", function () { show(data.examples[+select.value]); });
    show(data.examples[0]);
  }).catch(function (err) {
    mount.innerHTML = "<p>Reader data missing. Run <code>uv run docsite build</code>.</p>";
  });
})();
