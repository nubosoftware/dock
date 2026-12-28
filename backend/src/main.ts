import { fromEnv } from "./config.ts";
import { build } from "./server.ts";

const cfg = fromEnv(), port = Number(process.env.PORT ?? 8080), host = process.env.HOST ?? "127.0.0.1";
if (!cfg.relays.length) console.warn("RELAYS is not set: only direct connections will work.");
if (cfg.signup !== "open" && !cfg.signup.length) console.warn("ALLOWED_USERS is empty: nobody new can sign in. The refusal page shows the ID to add.");
const app = build(cfg);
app.server.listen(port, host, () => console.log(`listening on ${host}:${port} for ${cfg.publicUrl}`));
for (const s of ["SIGINT", "SIGTERM"] as const) process.once(s, () => void app.close().then(() => process.exit(0)));
