### A Pluto.jl notebook ###
# v0.20.28

using Markdown
using InteractiveUtils

# This Pluto notebook uses @bind for interactivity. When running this notebook outside of Pluto, the following 'mock version' of @bind gives bound variables a default value (instead of an error).
macro bind(def, element)
    #! format: off
    return quote
        local iv = try Base.loaded_modules[Base.PkgId(Base.UUID("6e696c72-6542-2067-7265-42206c756150"), "AbstractPlutoDingetjes")].Bonds.initial_value catch; b -> missing; end
        local el = $(esc(element))
        global $(esc(def)) = Core.applicable(Base.get, el) ? Base.get(el) : iv(el)
        el
    end
    #! format: on
end

# ╔═╡ 2ef150da-8048-4173-aa8e-cee1cde7845e
begin
    import Pkg
    Pkg.activate(joinpath(@__DIR__, ".."))
    using JSON, Plots, PlutoUI, Distributions, Statistics
end

# ╔═╡ 54562bf0-1662-471f-9e14-9650d9ec8f8f
md"""
# Mass judgments from cluster runs

Each curve averages the saved run judgments at each video frame. One run is one modeled subject.
Its judgment is the posterior-weighted mean of the particles’ log₂(ramp mass / table mass).
Bands show pointwise 95% Student-t confidence intervals across runs. The second figure shows
the sample variance across those same runs. Both require at least two completed runs.

Choose a batch and a material pair. Refresh to include files that have finished since opening the notebook.
"""

# ╔═╡ 8b9098b7-9086-4aaa-8d36-b8044f8247de
@bind refresh CounterButton("Refresh saved runs")

# ╔═╡ 735071d0-8c41-4688-baa1-86c410321126
begin
    refresh
    results_root = normpath(joinpath(@__DIR__, "..", "results", "model_inference"))
    batches = isdir(results_root) ? reverse(filter(name ->
        isfile(joinpath(results_root, name, "settings.json")), readdir(results_root))) : String[]
    md"""Batch $(@bind batch Select(isempty(batches) ? [""] : batches))"""
end

# ╔═╡ 16c166e7-2b04-465d-b0a7-ac16885096a8
begin
    settings = isempty(batch) ? nothing : JSON.parsefile(joinpath(results_root, batch, "settings.json"))
    md"""Material pair $(@bind pair Select(isnothing(settings) ? [""] : String.(settings["scenes"])))"""
end

# ╔═╡ 6e932d87-93db-4a0b-918d-7c203daa01a7
function read_panel(folder, models)
    metadata = JSON.parsefile(joinpath(folder, "scene.json"))
    series = NamedTuple[]
    for model in models
        dir = joinpath(folder, model)
        files = isdir(dir) ? filter(f -> occursin(r"^run_\d+\.json$", f), readdir(dir)) : String[]
        isempty(files) && continue
        runs = [JSON.parsefile(joinpath(dir, f)) for f in files]
        samples = hcat([Float64.(r["judgment_log2"]) for r in runs]...)
        n = size(samples, 2)
        avg = vec(mean(samples; dims=2))
        variance = n > 1 ? vec(var(samples; dims=2)) : fill(NaN, length(avg))
        ci = n > 1 ? quantile(TDist(n-1), 0.975) .* sqrt.(variance ./ n) : zero(avg)
        proposals = sum(r["proposals"] for r in runs)
        acceptance = proposals == 0 ? missing : sum(r["accepted"] for r in runs) / proposals
        push!(series, (; model, n, avg, variance, ci, acceptance))
    end
    return (; metadata, series)
end

# ╔═╡ c83f7272-8cc4-4bb0-9f59-cbe446faa9f6
panels = let
    refresh
    dirs = [joinpath(results_root, batch, pair * "_" * suffix) for suffix in ("congruent", "violation")]
    isempty(pair) ? [] : [read_panel(d, settings["models"]) for d in dirs if isfile(joinpath(d, "scene.json"))]
end

# ╔═╡ a04e3c96-74c4-477d-9226-3c3eca197719
md"""
Models $(@bind plotted_models MultiCheckBox(["msc", "pf", "drift"]; default=["msc", "pf", "drift"], select_all=true))

Show 95% confidence bands $(@bind show_intervals CheckBox(default=true))
"""

# ╔═╡ a94c8bf8-3020-47b3-a204-78eb65040060
@bind plot_axes PlutoUI.combine() do Child
    md"""
    **Mass plot** · Automatic limits $(Child("mass_auto", CheckBox(default=true)))
    · Minimum $(Child("mass_min", NumberField(-1000.0:0.1:1000.0; default=-4.0)))
    · Maximum $(Child("mass_max", NumberField(-1000.0:0.1:1000.0; default=4.0)))

    **Variance plot** · Automatic limits $(Child("var_auto", CheckBox(default=true)))
    · Minimum $(Child("var_min", NumberField(-1000.0:0.1:1000.0; default=0.0)))
    · Maximum $(Child("var_max", NumberField(-1000.0:0.1:1000.0; default=1.0)))
    """
end

# ╔═╡ 6fd3e5f1-4e43-43eb-a639-da9724f689ca
function comparison_plot(panels, selected; variance=false, bands=false, limits=nothing)
    isempty(panels) && return md"No saved conditions yet. Run the cluster script and refresh."
    isempty(selected) && return md"Select at least one model."
    figures = Plots.Plot[]
    values = Float64[]
    colors = Dict("msc" => :seagreen4, "pf" => :steelblue4, "drift" => :darkorange3)
    for panel in panels
        data = panel.metadata
        spec = data["spec"]
        condition = spec["congruent"] ? "Congruent" : "Incongruent"
        ratio = spec["mass_ratio"]
        ratio_label = ratio >= 1 ? "$(ratio):1" : "1:$(1/ratio)"
        x = data["time_ms"]
        p = plot(; title="$condition · physical $ratio_label", xlims=extrema(x),
                 xlabel="Time relative to physical contact (ms)", legend=:bottomleft,
                 ylabel=variance ? "Sample variance of log₂ judgments" : "Mean log₂(ramp / table)",
                 bottom_margin=12Plots.mm, left_margin=6Plots.mm, gridalpha=0.12)
        for s in panel.series
            s.model in selected || continue
            variance && s.n < 2 && continue
            y = variance ? s.variance : s.avg
            band = !variance && bands && s.n > 1 ? s.ci : nothing
            append!(values, isnothing(band) ? extrema(y) : (minimum(y .- band), maximum(y .+ band)))
            plot!(p, x, y; ribbon=band, color=colors[s.model], lw=2, fillalpha=0.14,
                  label="$(s.model) (n=$(s.n))")
        end
        probes = data["probes"]
        ticks = Float64[probe["time_ms"] for probe in probes]
        labels = [string(probe["label"], "\n", probe["nominal_ms"]) for probe in probes]
        labels[[2, 3]] .= "\n\n" .* labels[[2, 3]]
        vline!(p, ticks; color=:gray45, ls=:dot, label="")
        vline!(p, [0.0]; color=:black, ls=:dash, label="Physical contact")
        insert!(ticks, 3, 0.0)
        insert!(labels, 3, "Contact\n0")
        xticks!(p, ticks, labels)
        variance || hline!(p, [log2(ratio)]; color=:black, ls=:dashdot, label="Physical ratio")
        push!(figures, p)
    end
    isempty(values) && return variance ? md"Variance needs two completed runs for a selected model." :
                                         md"Waiting for a completed run for a selected model."
    if isnothing(limits)
        lo, hi = extrema(values)
        pad = hi > lo ? 0.05*(hi-lo) : max(0.05*abs(lo), 0.05)
        limits = (variance ? max(0.0, lo-pad) : lo-pad, hi+pad)
    end
    limits[1] < limits[2] || return md"Choose a maximum greater than the minimum."
    return plot(figures...; layout=(1, length(figures)), link=:y, ylims=limits, size=(1380, 590),
                plot_title=variance ? "Between-run variability" : "Posterior mass judgments")
end

# ╔═╡ fc672869-b12e-4e4f-bc07-64c1573ec305
comparison_plot(panels, plotted_models; bands=show_intervals,
    limits=plot_axes.mass_auto ? nothing : (plot_axes.mass_min, plot_axes.mass_max))

# ╔═╡ 6661e690-7b28-439f-9291-b2493ee42c0f
comparison_plot(panels, plotted_models; variance=true,
    limits=plot_axes.var_auto ? nothing : (plot_axes.var_min, plot_axes.var_max))

# ╔═╡ 9868dd71-b123-4d92-aa28-121bbba8909f
[(; condition=p.metadata["condition"], s.model, completed=s.n, planned=settings["runs"],
    mh_acceptance=s.acceptance) for p in panels for s in p.series]

# ╔═╡ Cell order:
# ╠═2ef150da-8048-4173-aa8e-cee1cde7845e
# ╟─54562bf0-1662-471f-9e14-9650d9ec8f8f
# ╠═8b9098b7-9086-4aaa-8d36-b8044f8247de
# ╠═735071d0-8c41-4688-baa1-86c410321126
# ╠═16c166e7-2b04-465d-b0a7-ac16885096a8
# ╠═6e932d87-93db-4a0b-918d-7c203daa01a7
# ╠═c83f7272-8cc4-4bb0-9f59-cbe446faa9f6
# ╟─a04e3c96-74c4-477d-9226-3c3eca197719
# ╠═a94c8bf8-3020-47b3-a204-78eb65040060
# ╠═6fd3e5f1-4e43-43eb-a639-da9724f689ca
# ╠═fc672869-b12e-4e4f-bc07-64c1573ec305
# ╠═6661e690-7b28-439f-9291-b2493ee42c0f
# ╠═9868dd71-b123-4d92-aa28-121bbba8909f
