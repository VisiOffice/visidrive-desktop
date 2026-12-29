package main

import "core:fmt"
import "core:strings"
import rt "visidrive:runtime"

Status_Dot :: enum u8 {
	Muted,
	Ok,
	Syncing,
	Warning,
	Error,
}

Status_Summary :: struct {
	headline: string,
	subtitle: string,
	dot:      Status_Dot,
}

compute_status_summary :: proc(
	snap: rt.Daemon_Snapshot,
	signing_in: bool,
	now_unix: i64,
	allocator := context.temp_allocator,
) -> Status_Summary {
	if signing_in {
		return {
			headline = strings.clone("Waiting for browser sign-in…", allocator),
			subtitle = strings.clone("Complete sign-in in your browser to link this computer", allocator),
			dot      = .Syncing,
		}
	}
	if !snap.signed_in {
		return {
			headline = strings.clone("Not signed in", allocator),
			subtitle = strings.clone("Link this device to sync ~/VisiDrive with VisiOffice Drive", allocator),
			dot      = .Muted,
		}
	}

	switch snap.phase {
	case .Signed_Out:
		return {
			headline = strings.clone("Not signed in", allocator),
			subtitle = strings.clone("Link this device to start syncing", allocator),
			dot      = .Muted,
		}
	case .Syncing:
		return {
			headline = strings.clone("Syncing…", allocator),
			subtitle = fmt.aprintf("Watching %s · %d tracked", snap.sync_dir, snap.tracked_count, allocator = allocator),
			dot      = .Syncing,
		}
	case .Paused:
		return {
			headline = strings.clone("Syncing paused", allocator),
			subtitle = fmt.aprintf("%d tracked items · resume anytime", snap.tracked_count, allocator = allocator),
			dot      = .Warning,
		}
	case .Bulk_Delete_Paused:
		return {
			headline = strings.clone("Action needed: bulk delete paused", allocator),
			subtitle = strings.clone(snap.bulk_delete_reason, allocator),
			dot      = .Warning,
		}
	case .Error:
		sub := snap.last_error if len(snap.last_error) > 0 else "Check your connection and retry"
		return {
			headline = strings.clone("Sync error", allocator),
			subtitle = strings.clone(sub, allocator),
			dot      = .Error,
		}
	case .Idle:
		when_str := rt.format_relative_time(snap.last_sync_unix, now_unix, context.temp_allocator)
		sub := fmt.aprintf("Last synced %s · %d tracked", when_str, snap.tracked_count, allocator = allocator)
		return {
			headline = strings.clone("Up to date", allocator),
			subtitle = sub,
			dot      = .Ok,
		}
	}
	return {
		headline = strings.clone("VisiDrive", allocator),
		subtitle = strings.clone("", allocator),
		dot      = .Muted,
	}
}

compute_tray_tooltip :: proc(snap: rt.Daemon_Snapshot, signing_in: bool, allocator := context.temp_allocator) -> string {
	if signing_in {
		return strings.clone("VisiDrive — Waiting for sign-in…", allocator)
	}
	if !snap.signed_in {
		return strings.clone("VisiDrive — Not signed in", allocator)
	}
	switch snap.phase {
	case .Signed_Out:
		return strings.clone("VisiDrive — Not signed in", allocator)
	case .Idle:
		return fmt.aprintf("VisiDrive — Up to date (%d items)", snap.tracked_count, allocator = allocator)
	case .Syncing:
		return strings.clone("VisiDrive — Syncing…", allocator)
	case .Paused:
		return strings.clone("VisiDrive — Paused", allocator)
	case .Bulk_Delete_Paused:
		return strings.clone("VisiDrive — Bulk delete paused (action needed)", allocator)
	case .Error:
		return strings.clone("VisiDrive — Sync error", allocator)
	}
	return strings.clone("VisiDrive", allocator)
}

storage_usage_fraction :: proc(used, quota: i64) -> f32 {
	if quota <= 0 || used <= 0 {
		return 0
	}
	frac := f32(f64(used) / f64(quota))
	return clamp(frac, 0, 1)
}

needs_tray_alert :: proc(snap: rt.Daemon_Snapshot) -> bool {
	if !snap.signed_in {
		return false
	}
	return snap.phase == .Error || snap.phase == .Bulk_Delete_Paused
}

truncate_display :: proc(s: string, max_chars: int, allocator := context.temp_allocator) -> string {
	if max_chars <= 3 || len(s) <= max_chars {
		return strings.clone(s, allocator)
	}
	// Trim at a valid UTF-8 byte boundary and append ASCII "..."
	cut := max_chars - 3
	for cut > 0 && (s[cut] & 0xC0) == 0x80 {
		cut -= 1
	}
	return fmt.aprintf("%s...", s[:cut], allocator = allocator)
}
