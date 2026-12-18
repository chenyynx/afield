import net from "node:net";

/**
 * Loopback-only TCP listener for the Phone Bridge (port of the v2 connector's
 * `local/phone_bridge.py`). The local iCTRL client points at this listener
 * instead of the phone; each accepted TCP connection becomes one phone
 * bridge, so HTTP keep-alive and the iCTRL client's connection reuse work
 * unchanged. A non-loopback host is refused outright.
 */

export const PHONE_BRIDGE_LOOPBACK_HOSTS = new Set(["127.0.0.1", "::1", "localhost"]);

export type PhoneBridgeConnectionHandler = (socket: net.Socket) => void | Promise<void>;

export interface PhoneBridgeLocalListenerOptions {
  host: string;
  port: number;
  onConnection: PhoneBridgeConnectionHandler;
}

export class PhoneBridgeLocalListener {
  readonly host: string;
  readonly port: number;
  private readonly onConnection: PhoneBridgeConnectionHandler;
  private server: net.Server | null = null;
  private boundPort: number | null = null;

  constructor(options: PhoneBridgeLocalListenerOptions) {
    this.host = options.host;
    this.port = options.port;
    this.onConnection = options.onConnection;
  }

  get isRunning(): boolean {
    return this.server !== null;
  }

  get listeningPort(): number | null {
    return this.boundPort;
  }

  get baseUrl(): string {
    const host = this.host.includes(":") && !this.host.startsWith("[") ? `[${this.host}]` : this.host;
    const port = this.boundPort ?? this.port;
    return `http://${host}:${port}`;
  }

  async start(): Promise<boolean> {
    if (this.server) return true;
    if (!PHONE_BRIDGE_LOOPBACK_HOSTS.has(this.host)) return false;
    const server = net.createServer({ allowHalfOpen: true }, (socket) => {
      socket.on("error", () => undefined);
      void Promise.resolve(this.onConnection(socket)).catch(() => {
        socket.destroy();
      });
    });
    try {
      await new Promise<void>((resolve, reject) => {
        const onError = (err: Error): void => {
          server.off("listening", onListening);
          reject(err);
        };
        const onListening = (): void => {
          server.off("error", onError);
          resolve();
        };
        server.once("error", onError);
        server.once("listening", onListening);
        server.listen({ host: this.host, port: this.port });
      });
    } catch {
      server.close();
      return false;
    }
    const address = server.address();
    this.boundPort = address && typeof address === "object" ? address.port : this.port;
    this.server = server;
    return true;
  }

  async stop(): Promise<void> {
    const server = this.server;
    this.server = null;
    this.boundPort = null;
    if (!server) return;
    await new Promise<void>((resolve) => {
      server.close(() => resolve());
    });
  }
}
