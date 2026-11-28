import { useQuery } from "@tanstack/react-query";
import { getProject, listProjects, projectKeys } from "@/lib/projects";
import { basename } from "@/lib/vzctl";

/** Remembered project entry for `path` plus its display title. */
export function useProjectEntry(path: string) {
  const projectsQuery = useQuery({
    queryKey: projectKeys.all,
    queryFn: listProjects,
  });
  const project =
    projectsQuery.data?.find((entry) => entry.path === path) ??
    getProject(path);
  const title = project?.name ?? basename(path);
  return { project, title };
}
