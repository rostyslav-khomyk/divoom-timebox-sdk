# Contributing

Start with `make check`. A contribution can be a new hardware observation, a failing synthetic test or a code change. Report the exact model and flash family, build versions, expected behavior, observed result and which parts ran on hardware. Include units for all timing measurements.

- Separate raw flash offsets, runtime addresses and Thumb function pointers.
- Add a negative case as well as a successful test for changes to transport, address ranges or state transitions.
- Keep device-specific work out of the generic host. Preserve the hardware-free test path.
- Develop different images in RAM. Treat support for another layout as a new compatibility investigation. Never loosen the reference writer to accept an unknown hash.
- Submit only work you can license under Apache-2.0. No update kits, DLLs, raw firmware, extracted lookup tables, binaries embedding vendor bytes, private dumps, credentials, personal recordings or unsanitized USB logs.
- Review `git diff --cached --stat`, `git diff --cached --check` and the full staged diff. Use a secret scanner before publication. The ignore file cannot protect a forced addition or an already tracked file.

Hardware results are welcome even if no fix is known. Report the last successful milestone and whether recovery still enumerates. Do not perform a write just to reproduce someone else's report.
