import { Outlet } from "@tanstack/react-router";
import { AppShell } from "@/components/AppShell";
import { TerminalSessionRoot } from "@/components/TerminalDock";

export function RootLayout() {
  return (
    <TerminalSessionRoot>
      <AppShell>
        <Outlet />
      </AppShell>
    </TerminalSessionRoot>
  );
}
