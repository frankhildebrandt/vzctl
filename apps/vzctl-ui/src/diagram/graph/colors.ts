import type { Graph } from "@antv/x6";

// SVG elements resolve these on the mounted page, including nodes already
// selected or dragged. The original colors are the fallback for other hosts.
export const diagramColors = {
  outline: "var(--diagram-outline, #1c2b27)",
  surface: "var(--diagram-surface, #fffaf0)",
  text: "var(--diagram-text, #1c1915)",
  muted: "var(--diagram-muted, #5b564c)",
  accent: "var(--diagram-accent, #0f6a5a)",
  network: "var(--diagram-network, #eef6f3)",
  networkHeader: "var(--diagram-network-header, #d8ebe4)",
  gateway: "var(--diagram-gateway, #e8f0f6)",
  gatewayText: "var(--diagram-gateway-text, #3d4a52)",
  uplink: "var(--diagram-uplink, #8aa69c)",
  canvas: "var(--diagram-canvas, #f3efe6)",
  danger: "var(--diagram-danger, #9b2c2c)",
  route: "var(--diagram-route, #9b2c2c)",
  router: "var(--diagram-router, #faf0f0)",
  dockerOutline: "var(--diagram-docker-outline, #2a5a8a)",
  docker: "var(--diagram-docker, #eef4fa)",
};

// X6 encodes the dot grid in an SVG background image. Document CSS cannot
// reach that image, so redraw just the grid when the host supplies a color.
export function updateDiagramGrid(graph: Graph) {
  const color = getComputedStyle(graph.container).getPropertyValue("--diagram-grid").trim();
  if (color) graph.drawGrid({ type: "dot", args: { color, thickness: 1 } });
}
