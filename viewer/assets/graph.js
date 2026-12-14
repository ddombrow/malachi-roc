// Draws Graphviz DOT in the page: every element with `data-graphviz` (the
// DOT) gets it drawn as SVG inside, by Graphviz itself compiled to
// WebAssembly (/graphviz.js: @hpcc-js/wasm-graphviz 1.32.1, Apache-2.0, see
// graphviz.LICENSE), loaded only when a page has a graph. The elements are
// `data-ignore-morph`, so page updates keep the drawing; a changed graph
// comes as a new element (a new id), drawn when it arrives.
let graphviz;
async function draw(el) {
  const dot = el.dataset.graphviz;
  if (el.dataset.drawn === dot) return;
  el.dataset.drawn = dot;
  try {
    graphviz ??= import("/graphviz.js").then((m) => m.Graphviz.load());
    el.innerHTML = (await graphviz).dot(dot);
  } catch (err) {
    el.textContent = `Graphviz could not draw this: ${err}`;
  }
}
function scan(root) {
  if (root.matches?.("[data-graphviz]")) draw(root);
  root.querySelectorAll?.("[data-graphviz]").forEach(draw);
}
new MutationObserver((changes) => {
  for (const change of changes) change.addedNodes.forEach(scan);
}).observe(document.documentElement, { childList: true, subtree: true });
document.addEventListener("DOMContentLoaded", () => scan(document));
