/** The small portion of jatos.js used by this experiment (JATOS 3.11). */
export interface JatosApi {
  onLoad(callback: () => void): void;
  urlQueryParameters: Record<string, string | undefined>;
  studyInput?: {
    experiment_type?: string;
    probe_pairs?: unknown;
    probe_quota_per_pair?: unknown;
  };
  batchSessionVersioning?: boolean;
  batchSession?: {
    get(key: string): unknown;
    set(key: string, value: unknown): PromiseLike<unknown>;
  };
  studyId?: number;
  componentId?: number;
  batchId?: number;
  workerId?: number;
  studyResultId?: number;
  componentResultId?: number;
  submitResultData(data: string): Promise<unknown>;
  endStudy(): void;
}

declare global {
  interface Window {
    jatos?: JatosApi;
  }
}
