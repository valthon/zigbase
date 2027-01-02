import { defineConfig } from "vitest/config";

export default defineConfig({
  test: {
    include: ["test/**/*.test.ts"],
    exclude: ["test/integration/**"],
    environment: "node",
    // The bounded SDK runner verifies that the smoke suite actually ran.
    reporters: ["verbose"],
  },
});
