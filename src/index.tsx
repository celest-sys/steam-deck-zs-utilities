import { Field, PanelSection, PanelSectionRow, staticClasses } from "@decky/ui";
import { callable, definePlugin } from "@decky/api";
import { useEffect, useState } from "react";
import { FaSlidersH } from "react-icons/fa";

const getServerName = callable<[], string>("get_server_name");

function Content() {
  const [server, setServer] = useState("Checking…");

  useEffect(() => {
    getServerName().then(setServer, (e) => setServer(`Unavailable: ${e}`));
  }, []);

  return (
    <>
      <PanelSection title="Balance" />
      <PanelSection title="Audio server">
        <PanelSectionRow>
          <Field label={server} bottomSeparator="none" />
        </PanelSectionRow>
      </PanelSection>
    </>
  );
}

export default definePlugin(() => ({
  name: "Z's Utilities",
  titleView: <div className={staticClasses.Title}>Z's Utilities</div>,
  content: <Content />,
  icon: <FaSlidersH />,
}));
