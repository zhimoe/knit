export interface StreamOptions<TChunk = unknown> {
  args?: unknown[];
  onChunk?: (chunk: TChunk) => void;
  signal?: AbortSignal;
}

export interface NimiBridge {
  call(method: string, ...args: unknown[]): Promise<unknown>;
  stream(method: string, options?: StreamOptions): Promise<unknown>;
  cancel(id: number): void;
  reportError(message: string): void;
  on(name: string, fn: (payload: unknown) => void): () => void;
}

declare global {
  interface Window {
    nimi: NimiBridge;
    mygo?: NimiBridge;
  }
}

export function call<T>(method: string, ...args: unknown[]): Promise<T> {
  return window.nimi.call(method, ...args) as Promise<T>;
}

export function stream<TResult = unknown, TChunk = unknown>(
  method: string,
  options?: StreamOptions<TChunk>,
): Promise<TResult> {
  return window.nimi.stream(method, options as StreamOptions) as Promise<TResult>;
}

export function on<TPayload = unknown>(
  name: string,
  fn: (payload: TPayload) => void,
): () => void {
  return window.nimi.on(name, fn as (payload: unknown) => void);
}
