import { Graph } from "@antv/x6";
import { registerShapes, SHAPE_VM } from "../diagram/nodes/shapes";
import { updateDiagramGrid } from "@/diagram/graph/colors";
import { bind } from "./bridge";
import "./graph.css";

const container = document.getElementById("graph")!;
registerShapes();
const graph = new Graph({ container, autoResize: true, grid: { size: 8, visible: true } });
const node = graph.addNode({
  id: "fixture-vm", shape: SHAPE_VM, x: 64, y: 64,
  attrs: { title: { text: "Test-VM" }, subtitle: { text: "fixture-vm" } },
});

function coordinate(value: unknown): value is number {
  return typeof value === "number" && Number.isFinite(value) && Math.abs(value) <= 10000;
}
const bridge = bind("graph", (type, payload) => {
  if (type !== "graph.position" || payload.nodeID !== node.id || !coordinate(payload.x) || !coordinate(payload.y)) return;
  node.position(payload.x, payload.y);
  reportPosition();
}, (locale) => {
  const de = locale === "deDE";
  document.title = de ? "Topologie" : "Topology";
  node.attr("title/text", de ? "Test-VM" : "Test VM");
  container.setAttribute("aria-label", de ? "Topologie. Test-VM ziehen oder mit den Pfeiltasten verschieben."
    : "Topology. Drag the test VM or move it with the arrow keys.");
}, () => {
  updateDiagramGrid(graph);
});

function reportPosition() {
  const { x, y } = node.position();
  bridge.send("graph.move", { nodeID: node.id, x, y });
}
graph.on("node:moved", reportPosition);
const arrows: Record<string, [number, number]> = {
  ArrowUp: [0, -8], ArrowDown: [0, 8], ArrowLeft: [-8, 0], ArrowRight: [8, 0],
};
container.addEventListener("keydown", (event) => {
  const delta = arrows[event.key];
  if (!delta || event.metaKey || event.ctrlKey || event.altKey) return;
  event.preventDefault();
  const { x, y } = node.position();
  const nextX = x + delta[0], nextY = y + delta[1];
  if (!coordinate(nextX) || !coordinate(nextY)) return;
  node.position(nextX, nextY);
  reportPosition();
});
window.addEventListener("pagehide", () => { bridge.dispose(); graph.dispose(); }, { once: true });
bridge.send("ready");
