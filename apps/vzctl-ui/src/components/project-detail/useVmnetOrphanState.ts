import { useMemo, useState } from "react";
import { suggestReplacementCidr, type VmnetOrphanInfo } from "@/lib/vmnetOrphan";

/** State of the vmnet-orphan recovery dialog (CIDR stuck until reboot). */
export function useVmnetOrphanState() {
  const [orphan, setOrphan] = useState<VmnetOrphanInfo | null>(null);
  const [orphanBusy, setOrphanBusy] = useState(false);
  const [orphanError, setOrphanError] = useState<string | null>(null);

  const suggestedCidr = useMemo(() => {
    if (!orphan) return "";
    try {
      return suggestReplacementCidr(orphan.cidr, [orphan.cidr]);
    } catch {
      return "10.78.0.0/24";
    }
  }, [orphan]);

  return {
    orphan,
    setOrphan,
    orphanBusy,
    setOrphanBusy,
    orphanError,
    setOrphanError,
    suggestedCidr,
  };
}
