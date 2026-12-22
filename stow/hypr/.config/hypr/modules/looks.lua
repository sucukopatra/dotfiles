hl.config({
    general = {
	snap = {
	    enabled = true,
	    window_gap = 20,
	    monitor_gap = 20
	},
        gaps_in  = 5,
        gaps_out = 20,
        border_size = 0,
        resize_on_border = true,
        layout = "dwindle",
    },

    decoration = {
        rounding       = 10,
        rounding_power = 2,
        active_opacity   = 1.0,
        inactive_opacity = 1.0,

        shadow = {
            enabled = false,
        },

        blur = {
            enabled = false,
        },
    },

    animations = {
        enabled = true,
    },
})

