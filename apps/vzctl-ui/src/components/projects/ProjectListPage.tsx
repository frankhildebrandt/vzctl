import { Link, useNavigate } from "@tanstack/react-router";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { useState } from "react";
import { ConfirmDialog } from "@/components/ConfirmDialog";
import {
  Alert,
  ActionRow,
  Button,
  Card,
  EmptyState,
  FormField,
  Muted,
  PageHeader,
} from "@/components/ui";
import { createProjectFlexible } from "@/features/persistence/projectIo";
import { pickDirectory } from "@/lib/dialogs";
import { useT } from "@/lib/i18n";
import {
  forgetProject,
  formatOpenedAt,
  listProjects,
  projectKeys,
  rememberProject,
} from "@/lib/projects";
import { pickEnvironment } from "@/lib/vzctl";

export function ProjectListPage() {
  const t = useT();
  const navigate = useNavigate({ from: "/projects" });
  const queryClient = useQueryClient();
  const [error, setError] = useState<string | null>(null);
  const [createName, setCreateName] = useState("");
  const [pendingRemove, setPendingRemove] = useState<{
    path: string;
    name: string;
  } | null>(null);

  const projectsQuery = useQuery({
    queryKey: projectKeys.all,
    queryFn: listProjects,
  });

  const addMutation = useMutation({
    mutationFn: async () => {
      const path = await pickEnvironment();
      if (!path) return null;
      return rememberProject(path);
    },
    onSuccess: async (projects) => {
      if (!projects) return;
      await queryClient.invalidateQueries({ queryKey: projectKeys.all });
      const path = projects[0]?.path;
      if (path) {
        await navigate({ to: "/env", search: { path, tab: "ops" } });
      }
    },
    onError: (err) => setError(String(err)),
  });

  const createMutation = useMutation({
    mutationFn: async () => {
      const name = createName.trim();
      if (!name) throw new Error(t("projects.nameRequired"));
      const parent = await pickDirectory(t("projects.pickParent"));
      if (!parent) return null;
      const sep = parent.includes("\\") && !parent.includes("/") ? "\\" : "/";
      const slug = name
        .toLowerCase()
        .replace(/[^a-z0-9._-]+/g, "-")
        .replace(/^-+|-+$/g, "")
        .slice(0, 63);
      const path = `${parent.replace(/[/\\]+$/, "")}${sep}${slug}`;
      await createProjectFlexible(path, slug);
      await rememberProject(path);
      return path;
    },
    onSuccess: async (path) => {
      if (!path) return;
      setCreateName("");
      await queryClient.invalidateQueries({ queryKey: projectKeys.all });
      await navigate({ to: "/env", search: { path, tab: "ops" } });
    },
    onError: (err) => setError(String(err)),
  });

  const removeMutation = useMutation({
    mutationFn: async (path: string) => forgetProject(path),
    onSuccess: async () => {
      setPendingRemove(null);
      await queryClient.invalidateQueries({ queryKey: projectKeys.all });
    },
  });

  const projects = projectsQuery.data ?? [];
  const busy =
    addMutation.isPending ||
    removeMutation.isPending ||
    createMutation.isPending;

  return (
    <section>
      <PageHeader
        title={t("projects.title")}
        subtitle={t("projects.subtitle")}
        actions={
          <Button
            tone="secondary"
            disabled={busy}
            onClick={() => {
              setError(null);
              addMutation.mutate();
            }}
          >
            {addMutation.isPending ? t("projects.openBusy") : t("projects.open")}
          </Button>
        }
      />

      <Card
        className="create-project-card"
        title={t("projects.newTitle")}
        titleAs="h3"
        subtitle={t("projects.newHint")}
      >
        <ActionRow gap="md" style={{ flexWrap: "wrap" }}>
          <FormField
            label={<span className="sr-only">{t("projects.nameLabel")}</span>}
            variant="compact"
            style={{ flex: "1 1 12rem" }}
          >
            <input
              value={createName}
              onChange={(e) => setCreateName(e.target.value)}
              placeholder={t("projects.namePlaceholder")}
              aria-label={t("projects.nameLabel")}
              disabled={busy}
            />
          </FormField>
          <Button
            disabled={busy || !createName.trim()}
            onClick={() => {
              setError(null);
              createMutation.mutate();
            }}
          >
            {createMutation.isPending ? t("projects.createBusy") : t("projects.create")}
          </Button>
        </ActionRow>
      </Card>

      {error ? (
        <Alert title={t("common.error")}>{error}</Alert>
      ) : null}

      {projects.length === 0 ? (
        <EmptyState
          title={t("projects.emptyTitle")}
          message={t("projects.emptyHint")}
        />
      ) : (
        <ul className="project-list">
          {projects.map((project) => (
            <li key={project.path} className="project-item">
              <Link
                to="/env"
                search={{ path: project.path, tab: "ops" }}
                className="project-link"
              >
                <span className="project-name">{project.name}</span>
                <span className="path">{project.path}</span>
                <Muted as="span" className="project-meta">
                  {t("stack.openedAt", { date: formatOpenedAt(project.openedAt) })}
                </Muted>
              </Link>
              <Button
                tone="secondary"
                disabled={busy}
                onClick={() =>
                  setPendingRemove({ path: project.path, name: project.name })
                }
              >
                {t("projects.remove")}
              </Button>
            </li>
          ))}
        </ul>
      )}

      <ConfirmDialog
        open={pendingRemove != null}
        title={t("projects.removeTitle")}
        message={
          pendingRemove
            ? t("projects.removeMessage", { name: pendingRemove.name })
            : ""
        }
        confirmLabel={t("projects.removeLabel")}
        busy={removeMutation.isPending}
        onCancel={() => {
          if (!removeMutation.isPending) setPendingRemove(null);
        }}
        onConfirm={() => {
          if (pendingRemove) removeMutation.mutate(pendingRemove.path);
        }}
      />
    </section>
  );
}
