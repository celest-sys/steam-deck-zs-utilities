import {
  ButtonItem,
  ConfirmModal,
  DialogButton,
  DropdownItem,
  Field,
  Focusable,
  PanelSection,
  PanelSectionRow,
  SliderField,
  TextField,
  ToggleField,
  showModal,
  staticClasses,
} from "@decky/ui";
import { addEventListener, callable, definePlugin, removeEventListener } from "@decky/api";
import { useEffect, useRef, useState } from "react";
import { FaSlidersH } from "react-icons/fa";
import { leaveOwnPanel, UpdateSection } from "./update";

type State = {
  balance: number;
  autoCorrect: boolean;
  status: string;
  reappliedAt: number | null;
  eq: {
    bands: number[]; // dB, one per entry of BANDS
    selected: string | null; // a preset name, or null while unsaved
    basedOn: string | null; // the saved preset the sliders came from; Save overwrites it
    presets: string[];
    enabled: boolean; // off plays the bands flat, to compare
    preampDb: number;
    hdmi: string | null; // the connected HDMI output, if any
  };
};

// Preset actions also say whether they worked.
type Answer = State & { message: string | null };

type Pending = { call: () => Promise<State>; done: (s: State | null) => void };

const BANDS = ["62", "125", "250", "500", "1k", "2k", "4k", "8k"];

const getServerName = callable<[], string>("get_server_name");
const getState = callable<[], State>("get_state");
const setBalance = callable<[value: number], State>("set_balance");
const setAutoCorrect = callable<[on: boolean], State>("set_auto_correct");
const forceApply = callable<[], State>("force_apply");
const eqSetBand = callable<[index: number, db: number], State>("eq_set_band");
const eqSelect = callable<[name: string], Answer>("eq_select");
const eqSetEnabled = callable<[on: boolean], State>("eq_set_enabled");
const eqSave = callable<[], Answer>("eq_save");
const eqSaveAs = callable<[name: string], Answer>("eq_save_as");
const eqDelete = callable<[name: string], Answer>("eq_delete");

const signed = (db: number) => `${db > 0 ? "+" : db < 0 ? "−" : ""}${Math.abs(db).toFixed(1)} dB`;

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

// Dialogs opened from the Quick Access Menu follow CSS Loader's preset dialog: Steam's
// ConfirmModal gets only onCancel, never closeModal, and the dialog closes itself exactly once
// when its work is done. The earlier custom ModalRoot dialog left the Steam UI unresponsive
// after a save on the Deck.

// Closes the dialog at most once, whichever of B, Cancel or the finished work comes first.
function useCloseOnce(closeModal?: () => void) {
  const closed = useRef(false);
  return () => {
    if (closed.current) return;
    closed.current = true;
    closeModal?.();
  };
}

// Asks for a preset name; the text field brings up the Steam keyboard. Stays open on a
// rejected name so the message can be read and the name fixed.
function SaveAsModal(props: { closeModal?: () => void; save: (name: string) => Promise<string | null> }) {
  const [name, setName] = useState("");
  const [message, setMessage] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);
  const close = useCloseOnce(props.closeModal);
  return (
    <ConfirmModal
      strTitle="Save EQ preset"
      strOKButtonText="Save"
      bOKDisabled={saving}
      onCancel={close}
      onOK={async () => {
        setSaving(true);
        const rejected = await props.save(name);
        setSaving(false);
        if (rejected) setMessage(rejected);
        else close();
      }}
    >
      <TextField label="Preset name" value={name} onChange={(e) => setName(e.target.value)} />
      {message && <div style={{ marginTop: "8px" }}>{message}</div>}
    </ConfirmModal>
  );
}

function DeleteModal(props: { closeModal?: () => void; name: string; remove: () => Promise<unknown> }) {
  const [busy, setBusy] = useState(false);
  const close = useCloseOnce(props.closeModal);
  return (
    <ConfirmModal
      strTitle={`Delete the preset "${props.name}"?`}
      strOKButtonText="Delete"
      bOKDisabled={busy}
      onCancel={close}
      onOK={async () => {
        setBusy(true);
        await props.remove();
        close();
      }}
    />
  );
}

function Content() {
  const [server, setServer] = useState("Checking…");
  // Controls stay off until a real state arrives, so the slider never starts from a guess.
  const [state, setState] = useState<State | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const [slider, setSlider] = useState(0);
  const [bands, setBands] = useState<number[]>(Array(BANDS.length).fill(0));
  const loaded = useRef(false);
  // One call in flight at a time. While one runs, only the latest value per control waits.
  const busy = useRef(false);
  const queue = useRef(new Map<string, Pending>());
  const [message, setMessage] = useState<string | null>(null);

  // States can lag behind a drag. The balance slider takes its value from the first state
  // only (the backend snaps it to 0 near the middle, which must not pull the slider back);
  // the EQ sliders follow states whenever no call is in flight.
  function receive(s: State) {
    if (!loaded.current) {
      loaded.current = true;
      setSlider(s.balance);
    }
    if (!busy.current) setBands(s.eq.bands);
    setProblem(null);
    setState(s);
  }

  function fail(e: unknown) {
    setProblem(`Error: ${e}`);
  }

  useEffect(() => {
    const listener = addEventListener<[State]>("state", receive);
    // Ask again every 2 s until both answers are in. Decky can lose the answer to a call made
    // while the backend starts or restarts, and the backend pushes state only when it changes,
    // so one lost answer would leave the panel on "Starting…".
    let named = false;
    const ask = () => {
      if (!named) {
        getServerName().then(
          (name) => {
            named = true;
            setServer(name);
          },
          (e) => {
            named = true;
            setServer(`Unavailable: ${e}`);
          },
        );
      }
      // While the backend is still starting this fails, and the next try or its first pushed
      // state loads the panel.
      if (!loaded.current) getState().then(receive, fail);
    };
    ask();
    const timer = setInterval(() => {
      if (named && loaded.current) clearInterval(timer);
      else ask();
    }, 2000);
    return () => {
      clearInterval(timer);
      removeEventListener("state", listener);
    };
  }, []);

  // Calls run in order. A newer call for the same control replaces one still waiting, whose
  // promise then gives null, as does a call that fails.
  function send<T extends State>(key: string, call: () => Promise<T>): Promise<T | null> {
    return new Promise((resolve) => {
      queue.current.get(key)?.done(null);
      queue.current.delete(key);
      queue.current.set(key, { call, done: (s) => resolve(s as T | null) });
      pump();
    });
  }

  async function pump() {
    if (busy.current) return;
    busy.current = true;
    let last: State | null = null;
    for (let next = queue.current.entries().next(); !next.done; next = queue.current.entries().next()) {
      const [key, pending] = next.value;
      queue.current.delete(key);
      try {
        last = await pending.call();
        receive(last);
        pending.done(last);
      } catch (e) {
        fail(e);
        pending.done(null);
      }
    }
    busy.current = false;
    // Put the sliders back where the backend has them, even if every call failed.
    if (last) setBands(last.eq.bands);
    else getState().then(receive, fail);
  }

  async function preset(key: string, call: () => Promise<Answer>): Promise<string | null> {
    const answer = await send(key, call);
    const outcome = answer ? answer.message : "The backend did not answer";
    setMessage(outcome);
    return outcome;
  }

  function saveAs() {
    showModal(<SaveAsModal save={(name) => preset("eq-save", () => eqSaveAs(name))} />);
  }

  function save() {
    const eq = state?.eq;
    if (eq?.basedOn && eq.presets.includes(eq.basedOn)) preset("eq-save", eqSave);
    else saveAs();
  }

  function remove() {
    const name = state?.eq.selected;
    if (!name || name === "Flat") return;
    showModal(<DeleteModal name={name} remove={() => preset("eq-delete", () => eqDelete(name))} />);
  }

  function move(value: number) {
    setSlider(value);
    send("balance", () => setBalance(snap(value)));
  }

  function moveBand(index: number, db: number) {
    setBands((b) => b.map((v, i) => (i === index ? db : v)));
    send(`band${index}`, () => eqSetBand(index, db));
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
      <PanelSection title="EQ">
        <PanelSectionRow>
          <Field
            label="Applies to HDMI/DisplayPort only"
            description={state?.eq.hdmi ? `On ${state.eq.hdmi}` : "No HDMI output connected"}
          />
        </PanelSectionRow>
        <PanelSectionRow>
          <DropdownItem
            label="Preset"
            rgOptions={[
              { data: "Flat", label: "Flat" },
              ...(state?.eq.presets ?? []).map((name) => ({ data: name, label: name })),
              ...(state?.eq.selected === null
                ? [{ data: null, label: state.eq.basedOn ? `Unsaved (${state.eq.basedOn})` : "Unsaved" }]
                : []),
            ]}
            selectedOption={state?.eq.selected ?? null}
            onChange={(option) => {
              if (option.data !== null) preset("eq-select", () => eqSelect(option.data));
            }}
            disabled={state === null}
          />
        </PanelSectionRow>
        <PanelSectionRow>
          <ToggleField
            label="EQ on"
            description="Turn off to hear the TV without the EQ and compare"
            checked={state?.eq.enabled ?? true}
            onChange={(on) => {
              setState((s) => s && { ...s, eq: { ...s.eq, enabled: on } });
              send("eq-enabled", () => eqSetEnabled(on));
            }}
            disabled={state === null}
          />
        </PanelSectionRow>
        <PanelSectionRow>
          <Focusable style={{ display: "flex", gap: "8px" }}>
            <DialogButton onClick={save} disabled={state === null} style={{ minWidth: 0 }}>
              Save
            </DialogButton>
            <DialogButton onClick={saveAs} disabled={state === null} style={{ minWidth: 0 }}>
              Save as…
            </DialogButton>
            <DialogButton
              onClick={remove}
              disabled={!state?.eq.selected || state.eq.selected === "Flat"}
              style={{ minWidth: 0 }}
            >
              Delete
            </DialogButton>
          </Focusable>
        </PanelSectionRow>
        {message && (
          <PanelSectionRow>
            <Field label={message} bottomSeparator="none" />
          </PanelSectionRow>
        )}
        {BANDS.map((freq, i) => (
          <PanelSectionRow key={freq}>
            <SliderField
              label={`${freq} Hz: ${signed(bands[i])}`}
              value={bands[i]}
              min={-12}
              max={12}
              step={0.5}
              onChange={(db) => moveBand(i, db)}
              disabled={state === null}
            />
          </PanelSectionRow>
        ))}
        <PanelSectionRow>
          <Field label="Preamp" bottomSeparator="none">
            {state ? (state.eq.enabled ? signed(state.eq.preampDb) : "Off") : "–"}
          </Field>
        </PanelSectionRow>
      </PanelSection>
      <PanelSection title="Audio server">
        <PanelSectionRow>
          <Field label={server} bottomSeparator="none" />
        </PanelSectionRow>
      </PanelSection>
      <UpdateSection />
    </>
  );
}

const NAME = "Z's Utilities";

export default definePlugin(() => ({
  name: NAME,
  titleView: <div className={staticClasses.Title}>Z's Utilities</div>,
  content: <Content />,
  icon: <FaSlidersH />,
  onDismount: () => leaveOwnPanel(NAME),
}));
