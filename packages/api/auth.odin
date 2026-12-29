package api

import "core:crypto"
import "core:crypto/hash"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "visidrive:httpclient"

// Loopback PKCE S256 device authentication matching visioffice-api #52:
//   1. Bind 127.0.0.1:0 (ephemeral port).
//   2. Open browser to https://drive.visioffice.app/auth/device?port=<p>&challenge=<S256>&state=<state>.
//   3. Receive GET /?code=<code>&state=<state> on loopback, verify state.
//   4. POST https://api.visioffice.app/api/device/token with {code, code_verifier, name, platform}.

@(private = "file")
BASE64URL_NO_PAD :: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

@(private = "file")
LOOPBACK_SUCCESS_HTML :: "HTTP/1.1 200 OK\r\n" +
	"Content-Type: text/html; charset=utf-8\r\n" +
	"Connection: close\r\n\r\n" +
	"<!doctype html><html><head><meta charset='utf-8'><title>VisiDrive — Signed In</title>" +
	"<style>body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;" +
	"background:#0f1117;color:#eef0f6;font-family:system-ui,-apple-system,sans-serif;}" +
	".card{background:#181b25;border:1px solid #2b3040;border-radius:14px;padding:32px 36px;max-width:420px;text-align:center;}" +
	"h1{margin:0 0 8px;font-size:20px;}p{margin:0;color:#9da5bc;font-size:14px;line-height:1.5;}</style></head>" +
	"<body><div class='card'><h1>Signed in to VisiDrive</h1>" +
	"<p>You can close this browser tab and return to VisiDrive.</p></div>" +
	"<script>setTimeout(function(){window.close();},1200);</script></body></html>"

@(private = "file")
LOOPBACK_ERROR_HTML :: "HTTP/1.1 400 Bad Request\r\n" +
	"Content-Type: text/html; charset=utf-8\r\n" +
	"Connection: close\r\n\r\n" +
	"<!doctype html><html><body style='background:#0f1117;color:#eef0f6;font-family:system-ui;padding:40px;text-align:center;'>" +
	"<h2>Sign-in could not be verified</h2><p>Please retry <code>visidrive login</code>.</p></body></html>"

@(private = "file")
LOOPBACK_NOT_FOUND :: "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"

base64url_encode :: proc(data: []byte, allocator := context.allocator) -> string {
	enc := base64.encode(data, BASE64URL_NO_PAD, context.temp_allocator)
	return strings.clone(strings.trim_right(enc, "="), allocator)
}

generate_random_token :: proc(num_bytes: int = 32, allocator := context.allocator) -> string {
	buf := make([]byte, num_bytes, context.temp_allocator)
	crypto.rand_bytes(buf)
	return base64url_encode(buf, allocator)
}

pkce_s256_challenge :: proc(verifier: string, allocator := context.allocator) -> string {
	digest: [32]byte
	hash.hash_bytes_to_buffer(.SHA256, transmute([]byte)verifier, digest[:])
	return base64url_encode(digest[:], allocator)
}

device_authorize_url :: proc(drive_origin: string, port: int, challenge: string, state: string, allocator := context.allocator) -> string {
	base := strings.trim_right(drive_origin, "/")
	return fmt.aprintf(
		"%s/auth/device?port=%d&challenge=%s&state=%s",
		base,
		port,
		url_encode_component(challenge, context.temp_allocator),
		url_encode_component(state, context.temp_allocator),
		allocator = allocator,
	)
}

// parse_loopback_callback extracts code and state from an HTTP request target
// such as "/?code=abc&state=xyz".
parse_loopback_callback :: proc(target: string, allocator := context.temp_allocator) -> (code: string, state: string, ok: bool) {
	qidx := strings.index_byte(target, '?')
	if qidx < 0 {
		return "", "", false
	}
	path_part := target[:qidx]
	if path_part != "/" && path_part != "/callback" {
		return "", "", false
	}
	query := target[qidx + 1:]
	for pair in strings.split_iterator(&query, "&") {
		eq := strings.index_byte(pair, '=')
		if eq < 0 {
			continue
		}
		k := pair[:eq]
		v := url_decode_component(pair[eq + 1:], context.temp_allocator)
		if k == "code" {
			code = strings.clone(v, allocator)
		} else if k == "state" {
			state = strings.clone(v, allocator)
		}
	}
	return code, state, len(code) > 0 && len(state) > 0
}

// login_via_browser runs the full interactive loopback PKCE sign-in flow and
// returns the redeemed Device_Token_Response.
login_via_browser :: proc(
	drive_origin: string,
	api_origin: string,
	device_name: string,
	platform: string,
	open_browser: proc(url: string) -> bool,
	allocator := context.allocator,
) -> (tok: Device_Token_Response, err_msg: string) {
	lsock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if lerr != nil {
		return {}, fmt.aprintf("failed to bind loopback port: %v", lerr, allocator = allocator)
	}
	defer net.close(lsock)

	bep, berr := net.bound_endpoint(lsock)
	if berr != nil || bep.port < 1024 {
		return {}, "failed to obtain ephemeral loopback port"
	}

	verifier := generate_random_token(32, context.temp_allocator)
	challenge := pkce_s256_challenge(verifier, context.temp_allocator)
	expected_state := generate_random_token(24, context.temp_allocator)

	auth_url := device_authorize_url(drive_origin, bep.port, challenge, expected_state, context.temp_allocator)
	fmt.printf("Opening browser to sign in:\n  %s\n", auth_url)
	if open_browser != nil && !open_browser(auth_url) {
		fmt.println("Could not launch browser automatically — open the URL above in your browser.")
	}

	// Wait for callback on 127.0.0.1:<port> (skipping favicon.ico or unrelated requests).
	received_code := ""
	for {
		csock, _, aerr := net.accept_tcp(lsock)
		if aerr != nil {
			return {}, fmt.aprintf("accept loopback callback failed: %v", aerr, allocator = allocator)
		}
		buf: [4096]u8
		n, rerr := net.recv_tcp(csock, buf[:])
		if rerr != nil || n <= 0 {
			net.close(csock)
			continue
		}
		req_str := string(buf[:n])
		line_end := strings.index(req_str, "\r\n")
		if line_end < 0 {
			line_end = strings.index_byte(req_str, '\n')
		}
		req_line := req_str[:line_end] if line_end >= 0 else req_str
		parts := strings.split(req_line, " ", context.temp_allocator)
		target := parts[1] if len(parts) >= 2 else ""

		code, state, ok := parse_loopback_callback(target, context.temp_allocator)
		if !ok {
			if strings.has_prefix(target, "/favicon") {
				_, _ = net.send_tcp(csock, transmute([]byte)string(LOOPBACK_NOT_FOUND))
				net.close(csock)
				continue
			}
			_, _ = net.send_tcp(csock, transmute([]byte)string(LOOPBACK_ERROR_HTML))
			net.close(csock)
			return {}, "callback did not contain a valid code and state"
		}

		if len(state) != len(expected_state) || crypto.compare_constant_time(transmute([]byte)state, transmute([]byte)expected_state) != 1 {
			_, _ = net.send_tcp(csock, transmute([]byte)string(LOOPBACK_ERROR_HTML))
			net.close(csock)
			return {}, "state mismatch in sign-in callback"
		}

		_, _ = net.send_tcp(csock, transmute([]byte)string(LOOPBACK_SUCCESS_HTML))
		net.close(csock)
		received_code = strings.clone(code, context.temp_allocator)
		break
	}

	return exchange_device_code(api_origin, received_code, verifier, device_name, platform, allocator)
}

exchange_device_code :: proc(
	api_origin: string,
	code: string,
	verifier: string,
	device_name: string,
	platform: string,
	allocator := context.allocator,
) -> (tok: Device_Token_Response, err_msg: string) {
	Payload :: struct {
		code:          string `json:"code"`,
		code_verifier: string `json:"code_verifier"`,
		name:          string `json:"name"`,
		platform:      string `json:"platform"`,
	}
	body_bytes, merr := json.marshal(Payload{
		code          = code,
		code_verifier = verifier,
		name          = device_name,
		platform      = platform,
	}, allocator = context.temp_allocator)
	if merr != nil {
		return {}, "failed to marshal token exchange payload"
	}

	url := fmt.tprintf("%s/api/device/token", strings.trim_right(api_origin, "/"))
	headers := []string{"Content-Type: application/json"}
	res := httpclient.post(url, string(body_bytes), headers, 20, context.temp_allocator)
	if res.err != "" {
		return {}, strings.clone(res.err, allocator)
	}
	if res.status != 200 {
		return {}, fmt.aprintf("token exchange failed (%d): %s", res.status, strings.trim_space(res.body), allocator = allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)res.body, &tok, allocator = allocator); uerr != nil {
		return {}, fmt.aprintf("invalid token response JSON: %v", uerr, allocator = allocator)
	}
	return tok, ""
}

refresh_device_token :: proc(c: ^Client, allocator := context.allocator) -> (resp: Device_Refresh_Response, err_msg: string) {
	url := fmt.tprintf("%s/api/device/refresh", strings.trim_right(c.api_origin, "/"))
	headers := []string{fmt.tprintf("Authorization: Bearer %s", c.token)}
	res := httpclient.post(url, "", headers, 20, context.temp_allocator)
	if res.err != "" {
		return {}, strings.clone(res.err, allocator)
	}
	if res.status != 200 {
		return {}, fmt.aprintf("refresh failed (%d): %s", res.status, strings.trim_space(res.body), allocator = allocator)
	}
	if uerr := json.unmarshal(transmute([]byte)res.body, &resp, allocator = allocator); uerr != nil {
		return {}, fmt.aprintf("invalid refresh JSON: %v", uerr, allocator = allocator)
	}
	return resp, ""
}

revoke_device :: proc(c: ^Client, device_id: string) -> string {
	url := fmt.tprintf("%s/api/devices/%s", strings.trim_right(c.api_origin, "/"), url_encode_component(device_id, context.temp_allocator))
	headers := []string{fmt.tprintf("Authorization: Bearer %s", c.token)}
	res := httpclient.del(url, headers, 15, context.temp_allocator)
	if res.err != "" {
		return res.err
	}
	if res.status != 204 && res.status != 200 && res.status != 404 {
		return fmt.tprintf("revoke failed (%d): %s", res.status, strings.trim_space(res.body))
	}
	return ""
}

open_system_browser :: proc(url: string) -> bool {
	when ODIN_OS == .Linux {
		proc_desc := os.Process_Desc{
			command = []string{"xdg-open", url},
		}
		_, err := os.process_start(proc_desc)
		return err == nil
	} else when ODIN_OS == .Darwin {
		proc_desc := os.Process_Desc{
			command = []string{"open", url},
		}
		_, err := os.process_start(proc_desc)
		return err == nil
	} else {
		return false
	}
}
