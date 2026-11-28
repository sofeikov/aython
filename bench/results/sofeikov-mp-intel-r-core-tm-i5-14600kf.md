# Bench results (sofeikov-mp-intel-r-core-tm-i5-14600kf)

Best of 7 alternating rounds per program. Ratio is ELF best divided by CPython best: below 1 favors the ELF, above 1 favors CPython. Times are wall-clock seconds on native hardware; see docs/bench-design.md for the method and what the numbers do and do not say.

| Program | ELF best (s) | CPython best (s) | ELF/CPython |
|---|---|---|---|
| `dictbench.py` | 0.001 | 0.010 | 0.06x |
| `fib20.py` | 0.001 | 0.012 | 0.12x |
| `fib30.py` | 0.085 | 0.052 | 1.64x |
| `listbuild.py` | 0.001 | 0.010 | 0.09x |
| `strbuild.py` | 0.002 | 0.015 | 0.15x |
| `sum10m.py` | 0.332 | 0.481 | 0.69x |
| `sumloop.py` | 0.004 | 0.013 | 0.31x |

## Per-round times

Best-of figures above; every round below, in run order (even rounds ran ELF first, odd rounds CPython first).

- `dictbench.py` ELF [0.001, 0.001, 0.001, 0.001, 0.001, 0.001, 0.001] CPython [0.012, 0.010, 0.012, 0.012, 0.016, 0.026, 0.015]
- `fib20.py` ELF [0.002, 0.001, 0.001, 0.002, 0.002, 0.001, 0.002] CPython [0.021, 0.012, 0.012, 0.016, 0.012, 0.014, 0.012]
- `fib30.py` ELF [0.096, 0.088, 0.086, 0.085, 0.085, 0.086, 0.087] CPython [0.060, 0.055, 0.052, 0.052, 0.052, 0.052, 0.052]
- `listbuild.py` ELF [0.001, 0.001, 0.001, 0.001, 0.001, 0.002, 0.003] CPython [0.010, 0.010, 0.010, 0.010, 0.010, 0.019, 0.026]
- `strbuild.py` ELF [0.003, 0.002, 0.002, 0.003, 0.003, 0.003, 0.004] CPython [0.015, 0.019, 0.019, 0.022, 0.024, 0.018, 0.025]
- `sum10m.py` ELF [0.347, 0.334, 0.339, 0.338, 0.336, 0.332, 0.332] CPython [0.555, 0.614, 0.489, 0.506, 0.481, 0.519, 0.491]
- `sumloop.py` ELF [0.005, 0.006, 0.006, 0.005, 0.005, 0.005, 0.004] CPython [0.015, 0.018, 0.024, 0.013, 0.023, 0.020, 0.014]
