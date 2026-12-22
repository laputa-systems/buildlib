use http_status

type Case = {code: Int, suffix: Str}

pure cases() -> List[Case] {
  [
    Case(code: 100, suffix: " Continue"), Case(code: 101, suffix: " Switching Protocols"),
    Case(code: 102, suffix: " Processing"), Case(code: 103, suffix: " Early Hints"),
    Case(code: 200, suffix: " OK"), Case(code: 201, suffix: " Created"), Case(code: 202, suffix: " Accepted"),
    Case(code: 203, suffix: " Non-Authoritative Information"), Case(code: 204, suffix: " No Content"),
    Case(code: 205, suffix: " Reset Content"), Case(code: 206, suffix: " Partial Content"),
    Case(code: 207, suffix: " Multi-Status"), Case(code: 208, suffix: " Already Reported"),
    Case(code: 226, suffix: " IM Used"), Case(code: 300, suffix: " Multiple Choices"),
    Case(code: 301, suffix: " Moved Permanently"), Case(code: 302, suffix: " Found"),
    Case(code: 303, suffix: " See Other"), Case(code: 304, suffix: " Not Modified"),
    Case(code: 305, suffix: " Use Proxy"), Case(code: 307, suffix: " Temporary Redirect"),
    Case(code: 308, suffix: " Permanent Redirect"), Case(code: 400, suffix: " Bad Request"),
    Case(code: 401, suffix: " Unauthorized"), Case(code: 402, suffix: " Payment Required"),
    Case(code: 403, suffix: " Forbidden"), Case(code: 404, suffix: " Not Found"),
    Case(code: 405, suffix: " Method Not Allowed"), Case(code: 406, suffix: " Not Acceptable"),
    Case(code: 407, suffix: " Proxy Authentication Required"), Case(code: 408, suffix: " Request Timeout"),
    Case(code: 409, suffix: " Conflict"), Case(code: 410, suffix: " Gone"),
    Case(code: 411, suffix: " Length Required"), Case(code: 412, suffix: " Precondition Failed"),
    Case(code: 413, suffix: " Content Too Large"), Case(code: 414, suffix: " URI Too Long"),
    Case(code: 415, suffix: " Unsupported Media Type"), Case(code: 416, suffix: " Range Not Satisfiable"),
    Case(code: 417, suffix: " Expectation Failed"), Case(code: 418, suffix: " I'm a Teapot"),
    Case(code: 421, suffix: " Misdirected Request"), Case(code: 422, suffix: " Unprocessable Content"),
    Case(code: 423, suffix: " Locked"), Case(code: 424, suffix: " Failed Dependency"),
    Case(code: 425, suffix: " Too Early"), Case(code: 426, suffix: " Upgrade Required"),
    Case(code: 428, suffix: " Precondition Required"), Case(code: 429, suffix: " Too Many Requests"),
    Case(code: 431, suffix: " Request Header Fields Too Large"), Case(code: 451, suffix: " Unavailable For Legal Reasons"),
    Case(code: 500, suffix: " Internal Server Error"), Case(code: 501, suffix: " Not Implemented"),
    Case(code: 502, suffix: " Bad Gateway"), Case(code: 503, suffix: " Service Unavailable"),
    Case(code: 504, suffix: " Gateway Timeout"), Case(code: 505, suffix: " HTTP Version Not Supported"),
    Case(code: 506, suffix: " Variant Also Negotiates"), Case(code: 507, suffix: " Insufficient Storage"),
    Case(code: 508, suffix: " Loop Detected"), Case(code: 510, suffix: " Not Extended"),
    Case(code: 511, suffix: " Network Authentication Required"),
  ]
}

test test_http_status_phrases_match_python {
  for item in cases() {
    assert http_status.suffix(item.code) == item.suffix, f"{item.code}: {http_status.suffix(item.code)}"
  }
  for code in [0, 99, -1, 299, 419, 420, 599, 600, 999] {
    assert http_status.suffix(code) == "", f"{code}: {http_status.suffix(code)}"
  }
}
