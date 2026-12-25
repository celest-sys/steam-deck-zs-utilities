import {
  ButtonItem,
  Field,
  PanelSection,
  PanelSectionRow,
  SliderField,
  ToggleField,
  staticClasses,
} from "@decky/ui";
import { addEventListener, callable, definePlugin, removeEventListener } from "@decky/api";
import { useEffect, useRef, useState } from "react";
import { FaSlidersH } from "react-icons/fa";

type State = {
  balance: number;
  autoCorrect: boolean;
  status: string;
  reappliedAt: number | null;
};

const getServerName = callable<[], string>("get_server_name");
const getState = callable<[], State>("get_state");
const setBalance = callable<[value: number], State>("set_balance");
const setAutoCorrect = callable<[on: boolean], State>("set_auto_correct");
const forceApply = callable<[], State>("force_apply");

// Close to the middle counts as centered, so a thumbstick can find neutral.
const snap = (value: number) => (Math.abs(value) <= 3 ? 0 : value);

// "R 25% (L −5.0 dB)": the near side stays at full volume; the far side follows (1 − |b|)².
function balanceLabel(value: number): string {
  const v = snap(value);
  if (v === 0) return "Center";
  const [near, far] = v > 0 ? ["R", "L"] : ["L", "R"];
  const pct = Math.abs(v);
  const db = 40 * Math.log10(1 - pct / 100);
  const farText = pct === 100 ? "muted" : `${db.toFixed(1).replace("-", "−")} dB`;
  return `${near} ${pct}% (${far} ${farText})`;
}

function Content() {
  const [server, setServer] = useState("Checking…");
  // Controls stay off until a real state arrives, so the slider never starts from a guess.
  const [state, setState] = useState<State | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const [slider, setSlider] = useState(0);
  const loaded = useRef(false);
  // One call in flight at a time; a value chosen meanwhile is sent when it returns.
  const sending = useRef(false);
  const queued = useRef<number | null>(null);

  // The slider takes the balance from the first state only: later ones can lag behind a drag.
  function receive(s: State) {
    if (!loaded.current) {
      loaded.current = true;
      setSlider(s.balance);
    }
    setProblem(null);
    setState(s);
  }

  function fail(e: unknown) {
    setProblem(`Error: ${e}`);
  }

  useEffect(() => {
    getServerName().then(setServer, (e) => setServer(`Unavailable: ${e}`));
    // While the backend is still starting this fails; its first pushed state then loads the panel.
    getState().then(receive, fail);
    const listener = addEventListener<[State]>("state", receive);
    return () => {
      removeEventListener("state", listener);
    };
  }, []);

  async function send(value: number) {
    queued.current = value;
    if (sending.current) return;
    sending.current = true;
    while (queued.current !== null) {
      const next = queued.current;
      queued.current = null;
      try {
        receive(await setBalance(next));
      } catch (e) {
        fail(e);
      }
    }
    sending.current = false;
  }

  function move(value: number) {
    setSlider(value);
    send(snap(value));
  }

  const reapplied = state?.reappliedAt
    ? `Re-applied at ${new Date(state.reappliedAt * 1000).toLocaleTimeString()}`
    : undefined;

  return (
    <>
      <PanelSection title="Balance">
        <PanelSectionRow>
          <SliderField
            label={balanceLabel(slider)}
            value={slider}
            min={-100}
            max={100}
            step={1}
            notchCount={3}
            notchLabels={[
              { notchIndex: 0, label: "L" },
              { notchIndex: 1, label: "C" },
              { notchIndex: 2, label: "R" },
            ]}
            notchTicksVisible
            onChange={move}
            disabled={state === null}
          />
        </PanelSectionRow>
        <PanelSectionRow>
          <ButtonItem layout="below" onClick={() => move(0)} disabled={state === null}>
            Center
          </ButtonItem>
        </PanelSectionRow>
        <PanelSectionRow>
          <ButtonItem
            layout="below"
            onClick={() => forceApply().then(receive, fail)}
            disabled={state === null}
          >
            Force apply
          </ButtonItem>
        </PanelSectionRow>
        <PanelSectionRow>
          <ToggleField
            label="Auto-correct"
            description="Re-apply when an output loses the balance"
            checked={state?.autoCorrect ?? true}
            onChange={(on) => setAutoCorrect(on).then(receive, fail)}
            disabled={state === null}
          />
        </PanelSectionRow>
        <PanelSectionRow>
          <Field label={problem ?? state?.status ?? "Starting…"} description={reapplied} bottomSeparator="none" />
        </PanelSectionRow>
      </PanelSection>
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
