(function () {
  var display = document.getElementById("display");
  var current = "0";
  var pendingValue = null;
  var pendingOp = null;
  var resetNext = false;

  function render() {
    display.textContent = current;
  }

  function applyOp(a, b, op) {
    if (op === "+") return a + b;
    if (op === "-") return a - b;
    if (op === "*") return a * b;
    if (op === "/") return b === 0 ? 0 : a / b;
    return b;
  }

  document.querySelector(".keys").addEventListener("click", function (ev) {
    var btn = ev.target.closest("button");
    if (!btn) return;
    if (btn.dataset.key) {
      if (resetNext || current === "0") {
        current = btn.dataset.key;
        resetNext = false;
      } else {
        current += btn.dataset.key;
      }
      render();
      return;
    }
    if (btn.dataset.op) {
      pendingValue = Number(current);
      pendingOp = btn.dataset.op;
      resetNext = true;
      return;
    }
    if (btn.dataset.action === "equals" && pendingOp !== null && pendingValue !== null) {
      current = String(applyOp(pendingValue, Number(current), pendingOp));
      pendingValue = null;
      pendingOp = null;
      resetNext = true;
      render();
      return;
    }
    if (btn.dataset.action === "clear") {
      current = "0";
      pendingValue = null;
      pendingOp = null;
      resetNext = false;
      render();
    }
  });

  window.__sampleCalculatorReady = true;
  render();
})();
