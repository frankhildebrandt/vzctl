import { createRootRoute, createRoute, redirect } from "@tanstack/react-router";
import { ContainerDetailPage } from "@/components/ContainerDetailPage";
import { ContainersPage } from "@/components/ContainersPage";
import { DoctorPage } from "@/components/DoctorPage";
import { ErrorsPage } from "@/components/ErrorsPage";
import { ImagesPage } from "@/components/ImagesPage";
import { NetworksPage } from "@/components/NetworksPage";
import { DashboardPage } from "@/components/pages";
import {
  ProjectDetailPage,
  type ProjectTab,
} from "@/components/project-detail/ProjectDetailPage";
import { ProjectListPage } from "@/components/projects/ProjectListPage";
import { RootLayout } from "@/components/RootLayout";
import { SettingsPage } from "@/components/SettingsPage";
import { VmDetailLayout } from "@/components/VmDetailLayout";
import {
  VmModifyPage,
  VmMountPage,
  VmOverviewPage,
  VmReplacePage,
} from "@/components/VmDetailPage";
import { VmListPage } from "@/components/VmListPage";
import { VmLogsPage } from "@/components/VmLogsPage";
import { VmServicesPage } from "@/components/VmServicesPage";
import { DEMO_PROJECT_PATH, enableDemoMode } from "@/lib/demo";
import { decodeVmIdParam } from "@/lib/vms";

export const rootRoute = createRootRoute({
  component: RootLayout,
});

type EnvSearch = {
  path: string;
  tab?: ProjectTab;
};

export const indexRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: "/",
  component: DashboardPage,
});

export const vmsRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: "/vms",
  component: VmListPage,
});

function vmStackSearch(search: Record<string, unknown>): { stackPath?: string } {
  return {
    stackPath:
      typeof search.stackPath === "string" && search.stackPath.length > 0
        ? search.stackPath
        : undefined,
  };
}

export const vmDetailRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: "/vms/$vmId",
  validateSearch: vmStackSearch,
  component: function VmDetailLayoutRoute() {
    const { vmId: rawVmId } = vmDetailRoute.useParams();
    const { stackPath } = vmDetailRoute.useSearch();
    return (
      <VmDetailLayout
        vmId={decodeVmIdParam(rawVmId)}
        stackPath={stackPath}
      />
    );
  },
});

export const vmOverviewRoute = createRoute({
  getParentRoute: () => vmDetailRoute,
  path: "/",
  component: function VmOverviewRoute() {
    const { vmId: rawVmId } = vmDetailRoute.useParams();
    return <VmOverviewPage vmId={decodeVmIdParam(rawVmId)} />;
  },
});

export const vmLogsRoute = createRoute({
  getParentRoute: () => vmDetailRoute,
  path: "logs",
  validateSearch: (search: Record<string, unknown>) => ({
    ...vmStackSearch(search),
    source:
      typeof search.source === "string" && search.source.length > 0
        ? search.source
        : undefined,
  }),
  component: function VmLogsRoute() {
    const { vmId: rawVmId } = vmDetailRoute.useParams();
    const { source, stackPath } = vmLogsRoute.useSearch();
    return (
      <VmLogsPage
        vmId={decodeVmIdParam(rawVmId)}
        source={source}
        stackPath={stackPath}
      />
    );
  },
});

export const vmShellRoute = createRoute({
  getParentRoute: () => vmDetailRoute,
  path: "shell",
  component: function VmShellRoute() {
    return null;
  },
});

export const vmConsoleRoute = createRoute({
  getParentRoute: () => vmDetailRoute,
  path: "console",
  component: function VmConsoleRoute() {
    return null;
  },
});

export const vmModifyRoute = createRoute({
  getParentRoute: () => vmDetailRoute,
  path: "modify",
  component: function VmModifyRoute() {
    const { vmId: rawVmId } = vmDetailRoute.useParams();
    const { stackPath } = vmDetailRoute.useSearch();
    return (
      <VmModifyPage vmId={decodeVmIdParam(rawVmId)} stackPath={stackPath} />
    );
  },
});

export const vmMountRoute = createRoute({
  getParentRoute: () => vmDetailRoute,
  path: "mount",
  component: function VmMountRoute() {
    const { vmId: rawVmId } = vmDetailRoute.useParams();
    const { stackPath } = vmDetailRoute.useSearch();
    return (
      <VmMountPage vmId={decodeVmIdParam(rawVmId)} stackPath={stackPath} />
    );
  },
});

export const vmReplaceRoute = createRoute({
  getParentRoute: () => vmDetailRoute,
  path: "replace",
  component: function VmReplaceRoute() {
    const { vmId: rawVmId } = vmDetailRoute.useParams();
    const { stackPath } = vmDetailRoute.useSearch();
    return (
      <VmReplacePage vmId={decodeVmIdParam(rawVmId)} stackPath={stackPath} />
    );
  },
});

export const vmServicesRoute = createRoute({
  getParentRoute: () => vmDetailRoute,
  path: "services",
  component: function VmServicesRoute() {
    const { vmId: rawVmId } = vmDetailRoute.useParams();
    return <VmServicesPage vmId={decodeVmIdParam(rawVmId)} />;
  },
});

export const vmContainersRoute = createRoute({
  getParentRoute: () => vmDetailRoute,
  path: "containers",
  component: function VmContainersRoute() {
    const { vmId: rawVmId } = vmDetailRoute.useParams();
    const { stackPath } = vmDetailRoute.useSearch();
    return (
      <ContainersPage
        vmId={decodeVmIdParam(rawVmId)}
        stackPath={stackPath}
      />
    );
  },
});

export const vmContainerDetailRoute = createRoute({
  getParentRoute: () => vmDetailRoute,
  path: "containers/$containerId",
  component: function VmContainerDetailRoute() {
    const { vmId: rawVmId, containerId: rawContainerId } =
      vmContainerDetailRoute.useParams();
    const { stackPath } = vmContainerDetailRoute.useSearch();
    return (
      <ContainerDetailPage
        vmId={decodeVmIdParam(rawVmId)}
        containerId={decodeURIComponent(rawContainerId)}
        stackPath={stackPath}
      />
    );
  },
});

export const projectsRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: "/projects",
  component: ProjectListPage,
});

export const networksRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: "/networks",
  component: NetworksPage,
});

export const doctorRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: "/doctor",
  component: DoctorPage,
});

export const errorsRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: "/errors",
  component: ErrorsPage,
});

export const settingsRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: "/settings",
  component: SettingsPage,
});

export const demoRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: "/demo",
  beforeLoad: () => {
    enableDemoMode();
    throw redirect({
      to: "/env",
      search: { path: DEMO_PROJECT_PATH, tab: "ops" },
    });
  },
  component: () => null,
});

export const imagesRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: "/images",
  component: ImagesPage,
});

export const envRoute = createRoute({
  getParentRoute: () => rootRoute,
  path: "/env",
  validateSearch: (search: Record<string, unknown>): EnvSearch => ({
    path: typeof search.path === "string" ? search.path : "",
    tab:
      search.tab === "topology" ||
      search.tab === "ops" ||
      search.tab === "config" ||
      search.tab === "debug"
        ? search.tab
        : undefined,
  }),
  beforeLoad: ({ search }) => {
    if (!search.path) {
      throw redirect({ to: "/projects" });
    }
  },
  component: function ProjectDetailRoute() {
    const { path, tab } = envRoute.useSearch();
    return <ProjectDetailPage path={path} tab={tab ?? "ops"} />;
  },
});
