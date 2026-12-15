import type { NextConfig } from "next";

const nextConfig: NextConfig = {
  // Emit a self-contained server (.next/standalone) with only the node_modules
  // it actually imports, so the container image does not ship the whole
  // dependency tree. `next dev` and `next start` are unaffected.
  output: "standalone",
};

export default nextConfig;
