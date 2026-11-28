# Bench results (sofeikov-mp-intel-r-core-tm-i5-14600kf)

Best of 7 alternating rounds per program. Ratio is ELF best divided by CPython best: below 1 favors the ELF, above 1 favors CPython. Times are wall-clock seconds on native hardware; see docs/bench-design.md for the method and what the numbers do and do not say.

| Program | ELF best (s) | CPython best (s) | ELF/CPython |
|---|---|---|---|
| `dictbench.py` | 0.001 | 0.008 | 0.07x |
| `fib20.py` | 0.001 | 0.009 | 0.09x |
| `fib30.py` | 0.076 | 0.051 | 1.48x |
| `listbuild.py` | 0.001 | 0.010 | 0.09x |
| `strbuild.py` | 0.001 | 0.008 | 0.17x |
| `sum10m.py` | 0.327 | 0.479 | 0.68x |
| `sumloop.py` | 0.004 | 0.012 | 0.31x |

## Per-round times

Best-of figures above; every round below, in run order (even rounds ran ELF first, odd rounds CPython first).

- `dictbench.py` ELF [0.001, 0.001, 0.001, 0.001, 0.001, 0.001, 0.001] CPython [0.010, 0.008, 0.013, 0.012, 0.012, 0.012, 0.012]
- `fib20.py` ELF [0.002, 0.001, 0.001, 0.002, 0.002, 0.001, 0.001] CPython [0.019, 0.010, 0.012, 0.022, 0.025, 0.009, 0.011]
- `fib30.py` ELF [0.094, 0.080, 0.077, 0.077, 0.076, 0.076, 0.077] CPython [0.052, 0.057, 0.053, 0.052, 0.052, 0.051, 0.052]
- `listbuild.py` ELF [0.001, 0.001, 0.001, 0.001, 0.003, 0.001, 0.001] CPython [0.010, 0.010, 0.011, 0.017, 0.017, 0.014, 0.018]
- `strbuild.py` ELF [0.006, 0.003, 0.007, 0.002, 0.001, 0.002, 0.003] CPython [0.031, 0.019, 0.021, 0.008, 0.013, 0.015, 0.013]
- `sum10m.py` ELF [0.348, 0.330, 0.333, 0.327, 0.331, 0.331, 0.334] CPython [0.500, 0.489, 0.509, 0.508, 0.479, 0.479, 0.514]
- `sumloop.py` ELF [0.004, 0.006, 0.007, 0.004, 0.005, 0.005, 0.005] CPython [0.017, 0.015, 0.021, 0.021, 0.022, 0.012, 0.021]
