import { ProjectOidcUplinkSection } from "@/components/ProjectOidcUplinkSection";
import { PageHeader } from "@/components/ui";
import { useT } from "@/lib/i18n";

/** "config" tab: stack-level overrides (OIDC uplink). */
export function ProjectConfigPanel({ path }: { path: string }) {
  const t = useT();
  return (
    <section>
      <PageHeader
        layout="detail"
        title={t("stack.configTitle")}
        subtitle={t("stack.configSubtitle")}
      />
      <ProjectOidcUplinkSection projectPath={path} />
    </section>
  );
}
