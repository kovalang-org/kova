// Both loading this module and the two turns that collect uncaught errors take longer than the test's limit.
await new Promise(resolve => setTimeout(resolve, 1200));

export function slow_turns() {
    const timer = globalThis.setTimeout;
    globalThis.setTimeout = callback => timer(callback, 600);
}
