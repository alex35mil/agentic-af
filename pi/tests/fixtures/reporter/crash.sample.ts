// A sample file for `tests/reporter.test.ts` that throws while loading.
console.error("sample stderr before the crash")
throw new Error("sample load error")
