import { cloudflare } from "@cloudflare/vite-plugin";
import { fileURLToPath } from "node:url";
import { buildSite } from "./build.js";

export default ({ command }) => {
  const preview = command === "serve";
  const publicDir = fileURLToPath(new URL(
    preview ? "./.cloudflare/site-preview/" : "./.cloudflare/site-assets/",
    import.meta.url,
  ));
  buildSite({ preview, directory: publicDir });
  return { appType: "mpa", publicDir, plugins: [cloudflare()] };
};
