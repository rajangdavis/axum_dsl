# frozen_string_literal: true

module AxumDsl
  # `send_file(path, content_type:)`: the response helper for a file named at run time (an Active Storage
  # blob, an upload the request chose). It reads the path when the request arrives, so the file need not be
  # declared beside the DSL file and is not copied into the crate; a path a request chooses is the
  # application's trust decision. The body language has no Result from a missing file: a read failure is a
  # plain 500, while a caller that wants a 404 checks the row first and answers 404 itself.
  #
  # The helper is only emitted as a call; this module carries the one Cargo feature it needs.
  module SendFile
    module_function

    def used?(ir) = ir["builtins"].to_a.include?("send_file")

    # tokio's `fs` feature enables `tokio::fs::read`, which the emitted helper awaits.
    def tokio_features(ir) = used?(ir) ? ", \"fs\"" : ""

    # `send_data(data, content_type:, filename:, disposition:, status:)`: response helper for in-memory
    # UTF-8 strings or bytes (CSV exports, generated PDFs, JSON downloads). Zero extra crates (does not
    # require tokio's `fs` feature). Sanitizes filenames against quote breakout and CRLF header injection.
    DISPOSITIONS = %w[inline attachment].freeze

    def send_data_used?(ir) = ir["builtins"].to_a.include?("send_data")

    def send_data_items(ir = nil)
      return [] if ir && !send_data_used?(ir)

      [
        '// send_data: in-memory response helper with safe Content-Disposition: written by the compiler',
        '#[allow(dead_code)]',
        'fn axum_dsl_sanitize_filename(filename: &str) -> String {',
        '    filename',
        '        .chars()',
        '        .filter(|&c| !c.is_control() && c != \'"\' && c != \'\\\\\' && c != \'/\' && c != \';\')',
        '        .map(|c| if c.is_ascii() { c } else { \'?\' })',
        '        .collect()',
        '}',
        '',
        '#[allow(dead_code)]',
        'fn axum_dsl_content_disposition(disposition: &str, filename: Option<&str>) -> String {',
        '    let kind = match disposition {',
        '        "inline" => "inline",',
        '        _ => "attachment",',
        '    };',
        '    match filename {',
        '        Some(raw) => {',
        '            let safe = axum_dsl_sanitize_filename(raw);',
        '            format!("{kind}; filename=\"{safe}\"")',
        '        }',
        '        None => kind.to_string(),',
        '    }',
        '}',
        '',
        '#[allow(dead_code)]',
        'fn axum_dsl_send_data(',
        '    data: impl Into<Vec<u8>>,',
        '    content_type: &str,',
        '    disposition: Option<&str>,',
        '    filename: Option<&str>,',
        '    status: ::axum::http::StatusCode,',
        ') -> ::axum::response::Response {',
        '    let bytes: Vec<u8> = data.into();',
        '    let mut response = ::axum::response::Response::new(::axum::body::Body::from(bytes));',
        '    *response.status_mut() = status;',
        '    if let Ok(ct) = ::axum::http::HeaderValue::from_str(content_type) {',
        '        response.headers_mut().insert(::axum::http::header::CONTENT_TYPE, ct);',
        '    }',
        '    if disposition.is_some() || filename.is_some() {',
        '        let header = axum_dsl_content_disposition(disposition.unwrap_or("attachment"), filename);',
        '        if let Ok(val) = ::axum::http::HeaderValue::from_str(&header) {',
        '            response.headers_mut().insert(::axum::http::header::CONTENT_DISPOSITION, val);',
        '        }',
        '    }',
        '    response',
        '}',
        ''
      ]
    end

    # Builds a Rust call expression invoking `axum_dsl_send_data`.
    def send_data_call(data_expr:, content_type_expr:, disposition: nil, filename_expr: nil, status_expr: "::axum::http::StatusCode::OK")
      disp = disposition ? "Some(#{AxumDsl.rstr(disposition.to_s)})" : "None"
      fname = filename_expr ? "Some(#{filename_expr})" : "None"
      "axum_dsl_send_data(#{data_expr}, #{content_type_expr}, #{disp}, #{fname}, #{status_expr})"
    end
  end
end
