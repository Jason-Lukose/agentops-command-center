// Next.js calls register() once, before the server accepts requests.
export async function register() {
  if (process.env.NEXT_RUNTIME === "nodejs") {
    const { validateConfigOrExit } = await import("./lib/config");
    validateConfigOrExit();
  }
}
