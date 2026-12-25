import { ButtonItem, Field, PanelSection, PanelSectionRow } from "@decky/ui";
import { useState } from "react";

const LATEST = "https://github.com/celest-sys/steam-deck-zs-utilities/releases/download/dev/zs-utilities.zip";

// Decky Loader's own installer, the one behind Developer > "Install Plugin from URL". @decky/api
// offers no install call, so this goes through the loader's backend route. Decky then shows its
// confirm prompt and, on OK, replaces this plugin and keeps its settings folder.
// Arguments: artifact URL, plugin name (as in plugin.json, so Decky finds and replaces this plugin),
// version ("dev" makes Decky read the name from the zip), hash ("" skips the check), install type.
const UPDATE = 2; // InstallType.UPDATE in Decky Loader 3.3 and 4.0

type Backend = { call: (route: string, ...args: unknown[]) => Promise<unknown> };

async function installLatest() {
  const backend = (window as unknown as { DeckyBackend?: Backend }).DeckyBackend;
  if (typeof backend?.call !== "function") {
    throw new Error("this Decky Loader version offers no install route");
  }
  await backend.call("utilities/install_plugin", LATEST, "Z's Utilities", "dev", "", UPDATE);
}

export function UpdateSection() {
  const [error, setError] = useState<string | null>(null);
  const [asking, setAsking] = useState(false);

  return (
    <PanelSection title="Plugin">
      <PanelSectionRow>
        <ButtonItem
          layout="below"
          disabled={asking}
          onClick={() => {
            setError(null);
            setAsking(true);
            installLatest()
              .catch((e) => setError(`Update failed: ${e}`))
              .finally(() => setAsking(false));
          }}
        >
          {asking ? "Asking Decky…" : "Update to the latest build"}
        </ButtonItem>
      </PanelSectionRow>
      {error && (
        <PanelSectionRow>
          <Field label={error} bottomSeparator="none" />
        </PanelSectionRow>
      )}
    </PanelSection>
  );
}
