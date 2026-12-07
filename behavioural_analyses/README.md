# Behavioural analyses

Open `pilot_probe_plot.ipynb` and select the repository's `py-env/bin/python`
as the notebook kernel. Install its dependencies from the repository root with:

```sh
./py-env/bin/python -m pip install -r behavioural_analyses/requirements.txt
```

Change `trial_type` and `measure` in the parameter cell, then run all cells.
Use `mass_value` (or `mass_values`) for mean mass with 95% confidence intervals,
`mass_uncertainty` for sample variance, or `confidence` for mean confidence
with +/-1 sample standard deviation bars.
The notebook loads the three pilot ZIPs from `data/data collection #1/` using
the existing parser. Baseline responses come from the five pre-study participants;
the probe responses use their respective study groups. Practice trials are omitted.

Mass judgments are transformed to `log2(ramp / table)` before taking the mean
or sample variance (`n-1`). Ratios of 2 and 0.5 become +1 and -1; equal mass
becomes 0. The mass plot uses a symmetric axis around 0. Confidence is the mean
reported percentage. Baseline and pre responses come from the same five
pre-study participants. The two lines share the same
baseline and pre summaries. Collision is a reference line at 0 ms, with no
measurement there.

Transform each response before averaging: the mean of log ratios treats
reciprocal judgments equally in opposite directions. Converting that mean
back with `2 ** mean_log_ratio` gives the geometric mean ratio.

The mass plot adds pointwise 95% Student's t confidence intervals for the mean
log2 judgment: `mean +/- t(0.975, n-1) * sqrt(variance / n)`. Each available
point uses 5 participants. The intervals are calculated
in log2 units, and the axis expands to show every endpoint. No second log
transform is applied. With five participants these are approximate intervals,
assuming roughly normally distributed log judgments. See the
[NIST explanation](https://itl.nist.gov/div898/software/dataplot/refman1/auxillar/conflimi.htm).

This pilot has during/post incongruent responses only for `metal_to_wood`.
Other trial types will have only the shared baseline/pre points on that line.
