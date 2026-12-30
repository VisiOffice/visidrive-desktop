package api

DEFAULT_API_ORIGIN   :: "https://api.visioffice.app"
DEFAULT_DRIVE_ORIGIN :: "https://drive.visioffice.app"

// Files larger than this threshold use resumable multipart uploads (#55).
MULTIPART_THRESHOLD :: i64(8 * 1024 * 1024)

Client :: struct {
	api_origin:   string, // e.g. https://api.visioffice.app
	drive_origin: string, // e.g. https://drive.visioffice.app
	token:        string, // Bearer device token (vd_...)
	device_id:    string,
}

Device_Token_Response :: struct {
	device_id:  string `json:"device_id"`,
	token:      string `json:"token"`,
	name:       string `json:"name"`,
	platform:   string `json:"platform"`,
	created_at: string `json:"created_at"`,
}

Device_Refresh_Response :: struct {
	device_id: string `json:"device_id"`,
	token:     string `json:"token"`,
}

Snapshot_Item_JSON :: struct {
	node_id:        string `json:"node_id"`,
	parent_id:      string `json:"parent_id"`,
	name:           string `json:"name"`,
	folder:         bool   `json:"folder"`,
	version_id:     string `json:"version_id"`,
	sha256:         string `json:"sha256"`,
	size:           i64    `json:"size"`,
	modified:       string `json:"modified"`,
	app:            string `json:"app"`,
	locked:         bool   `json:"locked"`,
	role:           string `json:"role"`,
	shared:         bool   `json:"shared"`,
	shared_root_id: string `json:"shared_root_id"`,
	owner_email:    string `json:"owner_email"`,
}

Snapshot_Page_JSON :: struct {
	cursor:          i64                  `json:"cursor"`,
	root_id:         string               `json:"root_id"`,
	shared_root_id:  string               `json:"shared_root_id"`,
	items:           []Snapshot_Item_JSON `json:"items"`,
	next_page_token: string               `json:"next_page_token"`,
	has_more:        bool                 `json:"has_more"`,
}

Change_Item_JSON :: struct {
	seq:        i64    `json:"seq"`,
	kind:       string `json:"kind"`,
	path:       string `json:"path"`,
	oldPath:    string `json:"oldPath"`,
	folder:     bool   `json:"folder"`,
	at:         string `json:"at"`,
	app:        string `json:"app"`,
	node_id:    string `json:"node_id"`,
	parent_id:  string `json:"parent_id"`,
	name:       string `json:"name"`,
	version_id: string `json:"version_id"`,
	sha256:     string `json:"sha256"`,
	size:       i64    `json:"size"`,
	modified:   string `json:"modified"`,
}

Changes_Feed_JSON :: struct {
	changes: []Change_Item_JSON `json:"changes"`,
	cursor:  i64                `json:"cursor"`,
	reset:   bool               `json:"reset"`,
}

Wait_Response_JSON :: struct {
	changed: bool `json:"changed"`,
	cursor:  i64  `json:"cursor"`,
	reset:   bool `json:"reset"`,
	timeout: bool `json:"timeout"`,
}

Upload_Commit_JSON :: struct {
	deduplicated:    bool   `json:"deduplicated"`,
	node_id:         string `json:"node_id"`,
	version_id:      string `json:"version_id"`,
	path:            string `json:"path"`,
	size:            i64    `json:"size"`,
	sha256:          string `json:"sha256"`,
	sha256_verified: bool   `json:"sha256_verified"`,
	scan_status:     string `json:"scan_status"`,
	modified:        string `json:"modified"`,
}

Presigned_Part_JSON :: struct {
	part_number: int    `json:"part_number"`,
	url:         string `json:"url"`,
	expires_at:  string `json:"expires_at"`,
}

Init_Upload_JSON :: struct {
	deduplicated: bool                  `json:"deduplicated"`,
	id:           string                `json:"id"`,
	upload_id:    string                `json:"upload_id"`,
	size:         i64                   `json:"size"`,
	part_size:    i64                   `json:"part_size"`,
	part_count:   int                   `json:"part_count"`,
	parts:        []Presigned_Part_JSON `json:"parts"`,
	// Populated when deduplicated == true:
	node_id:    string `json:"node_id"`,
	version_id: string `json:"version_id"`,
	path:       string `json:"path"`,
	sha256:     string `json:"sha256"`,
	modified:   string `json:"modified"`,
}

Refresh_Parts_JSON :: struct {
	parts: []Presigned_Part_JSON `json:"parts"`,
}

Sync_Move_Response_JSON :: struct {
	node_id:    string `json:"node_id"`,
	parent_id:  string `json:"parent_id"`,
	name:       string `json:"name"`,
	path:       string `json:"path"`,
	folder:     bool   `json:"folder"`,
	version_id: string `json:"version_id"`,
	size:       i64    `json:"size"`,
	sha256:     string `json:"sha256"`,
	modified:   string `json:"modified"`,
}

Download_URL_JSON :: struct {
	url:          string `json:"url"`,
	expires_at:   string `json:"expires_at"`,
	size:         i64    `json:"size"`,
	sha256:       string `json:"sha256"`,
	version_id:   string `json:"version_id"`,
	scan_status:  string `json:"scan_status"`,
	scan_warning: string `json:"scan_warning"`,
}

Status_JSON :: struct {
	bucket: string `json:"bucket"`,
	hosted: bool   `json:"hosted"`,
	used:   i64    `json:"used"`,
	quota:  i64    `json:"quota"`,
}
