import { ParameterType, type JsPsych } from "jspsych";

/** Allocate and load only after consent, with an idempotent retry on failure. */
export class PreparationPlugin {
  static info = {
    name: "experiment-preparation", version: "1.0.0",
    parameters: { prepare: { type: ParameterType.FUNCTION, default: undefined } }, data: {},
  };
  constructor(private jsPsych: JsPsych) {}
  trial(display: HTMLElement, trial: { prepare: () => Promise<void> }): void {
    const screen = document.createElement("div");
    screen.className = "intro-screen";
    const status = document.createElement("p");
    status.setAttribute("role", "status");
    const retry = document.createElement("button");
    retry.type = "button";
    retry.className = "primary-button";
    retry.disabled = true;
    let loading = false;
    let retryAt = 0;
    let countdown: number | undefined;
    const updateRetry = () => {
      const seconds = Math.max(0, Math.ceil((retryAt - Date.now()) / 1000));
      retry.disabled = loading || seconds > 0;
      retry.textContent = seconds > 0 ? `Reload in ${seconds}s`
        : loading ? "Loading stimuli…" : "Reload stimuli";
    };
    const prepare = async () => {
      // Give each attempt 15 seconds, and never start two loads at once.
      if (loading || Date.now() < retryAt) return;
      loading = true;
      retryAt = Date.now() + 15_000;
      window.clearInterval(countdown);
      updateRetry();
      countdown = window.setInterval(() => {
        updateRetry();
        if (Date.now() >= retryAt) window.clearInterval(countdown);
      }, 1000);
      status.className = "status-loading";
      status.textContent = "Loading practice and trial videos…";
      try {
        await trial.prepare();
        window.clearInterval(countdown);
        this.jsPsych.finishTrial({ record_type: "preparation" });
      } catch (error) {
        loading = false;
        status.className = "status-error";
        status.textContent = `Experiment setup failed: ${error instanceof Error ? error.message : String(error)}.`;
        updateRetry();
      }
    };
    retry.addEventListener("click", () => { void prepare(); });
    screen.append(status, retry);
    display.replaceChildren(screen);
    void prepare();
  }
}
