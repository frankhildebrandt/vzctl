import { diagramColors } from "@/diagram/graph/colors";
import { Graph } from "@antv/x6";

export const SHAPE_VM = "vzctl-vm";
export const SHAPE_NETWORK = "vzctl-network";
export const SHAPE_GATEWAY = "vzctl-gateway";
export const SHAPE_EDGE = "vzctl-edge";

const portCircle = {
  r: 5,
  magnet: true,
  strokeWidth: 1.5,
};

export function registerShapes(): void {
  // Overwrite registrations so port groups stay in sync with this module.

  Graph.registerNode(
    SHAPE_VM,
    {
      inherit: "rect",
      width: 200,
      height: 100,
      attrs: {
        body: {
          strokeWidth: 1.5,
          stroke: diagramColors.outline,
          fill: diagramColors.surface,
          rx: 8,
          ry: 8,
        },
        title: {
          text: "VM",
          refX: 12,
          refY: 18,
          fill: diagramColors.text,
          fontSize: 13,
          fontWeight: 600,
          textAnchor: "start",
          textVerticalAnchor: "middle",
        },
        subtitle: {
          text: "",
          refX: 12,
          refY: 40,
          fill: diagramColors.muted,
          fontSize: 11,
          textAnchor: "start",
          textVerticalAnchor: "middle",
        },
        nics: {
          text: "",
          refX: 12,
          refY: 62,
          fill: diagramColors.accent,
          fontSize: 11,
          textAnchor: "start",
          textVerticalAnchor: "top",
        },
      },
      markup: [
        { tagName: "rect", selector: "body" },
        { tagName: "text", selector: "title" },
        { tagName: "text", selector: "subtitle" },
        { tagName: "text", selector: "nics" },
      ],
      ports: {
        groups: {
          /** Connected secondary NICs + free "new" port. */
          nic: {
            position: {
              name: "right",
              args: { strict: true },
            },
            attrs: {
              circle: {
                ...portCircle,
                stroke: diagramColors.accent,
                fill: diagramColors.surface,
              },
            },
          },
        },
        items: [],
      },
    },
    true,
  );

  Graph.registerNode(
    SHAPE_NETWORK,
    {
      inherit: "rect",
      width: 360,
      height: 280,
      zIndex: 1,
      attrs: {
        body: {
          strokeWidth: 1.5,
          stroke: diagramColors.accent,
          fill: diagramColors.network,
          rx: 12,
          ry: 12,
        },
        header: {
          refWidth: "100%",
          height: 40,
          strokeWidth: 0,
          fill: diagramColors.networkHeader,
          rx: 12,
          ry: 12,
        },
        headerClip: {
          refWidth: "100%",
          y: 20,
          height: 20,
          fill: diagramColors.networkHeader,
          strokeWidth: 0,
        },
        title: {
          text: "Network",
          refX: 14,
          refY: 14,
          fill: diagramColors.text,
          fontSize: 13,
          fontWeight: 600,
          textAnchor: "start",
          textVerticalAnchor: "middle",
        },
        subtitle: {
          text: "",
          refX: 14,
          refY: 28,
          fill: diagramColors.muted,
          fontSize: 10,
          textAnchor: "start",
          textVerticalAnchor: "middle",
        },
        meta: {
          text: "",
          refX: "98%",
          refY: 20,
          fill: diagramColors.muted,
          fontSize: 10,
          textAnchor: "end",
          textVerticalAnchor: "middle",
        },
      },
      markup: [
        { tagName: "rect", selector: "body" },
        { tagName: "rect", selector: "header" },
        { tagName: "rect", selector: "headerClip" },
        { tagName: "text", selector: "title" },
        { tagName: "text", selector: "subtitle" },
        { tagName: "text", selector: "meta" },
      ],
      ports: {
        groups: {
          uplink: {
            position: { name: "top", args: { strict: true } },
            attrs: {
              circle: {
                ...portCircle,
                stroke: diagramColors.muted,
                fill: diagramColors.canvas,
              },
            },
          },
          /** NIC attachments (multi-homing) */
          attach: {
            position: { name: "bottom", args: { strict: true } },
            attrs: {
              circle: {
                ...portCircle,
                stroke: diagramColors.accent,
                fill: diagramColors.surface,
                r: 6,
              },
            },
          },
          routeLeft: {
            position: { name: "left", args: { strict: true } },
            attrs: {
              circle: {
                ...portCircle,
                stroke: diagramColors.route,
                fill: diagramColors.router,
              },
            },
          },
          routeRight: {
            position: { name: "right", args: { strict: true } },
            attrs: {
              circle: {
                ...portCircle,
                stroke: diagramColors.route,
                fill: diagramColors.router,
              },
            },
          },
        },
        items: [],
      },
    },
    true,
  );

  Graph.registerNode(
    SHAPE_GATEWAY,
    {
      inherit: "path",
      width: 100,
      height: 68,
      // Internet/cloud silhouette — scaled via refD to node bbox
      path: "M 25 55 C 8 55 2 42 8 32 C 0 28 -2 16 10 14 C 12 4 24 -2 36 4 C 44 -4 62 -2 68 10 C 82 6 96 16 92 30 C 102 34 100 50 88 54 C 82 62 40 64 25 55 Z",
      attrs: {
        body: {
          strokeWidth: 1.5,
          stroke: diagramColors.muted,
          fill: diagramColors.gateway,
        },
        label: {
          text: "Internet",
          fill: diagramColors.gatewayText,
          fontSize: 11,
          fontWeight: 600,
          refX: "50%",
          refY: "55%",
          textAnchor: "middle",
          textVerticalAnchor: "middle",
        },
      },
      ports: {
        groups: {
          down: {
            position: { name: "bottom", args: { strict: true } },
            attrs: {
              circle: {
                ...portCircle,
                stroke: diagramColors.muted,
                fill: diagramColors.surface,
              },
            },
          },
        },
        items: [{ id: "down", group: "down" }],
      },
    },
    true,
  );

  Graph.registerEdge(
    SHAPE_EDGE,
    {
      inherit: "edge",
      attrs: {
        line: {
          stroke: diagramColors.muted,
          strokeWidth: 1.5,
          targetMarker: { name: "classic", size: 7 },
        },
      },
      router: {
        name: "manhattan",
        args: { padding: 16, startDirections: ["top"], endDirections: ["bottom"] },
      },
      connector: { name: "rounded", args: { radius: 8 } },
    },
    true,
  );
}
