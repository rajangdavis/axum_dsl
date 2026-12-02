# frozen_string_literal: true

module AxumDsl
  module Db
    # The MySQL backend (sqlx 0.8 + tokio + rustls): everything specific to MySQL lives here, matching the narrow
    # contract Db::Sqlite exposes (deps, items, start_lines, schema_check_lines). DSL SQL keeps :name
    # placeholders everywhere; this backend rewrites them to MySQL ? placeholders at compile time using
    # Db::Sql.placeholders and emits typed .bind(...) chains in exact occurrence order.
    module Mysql
      RUST = { "i64" => "i64", "string" => "String", "f64" => "f64", "bool" => "bool", "time" => "String" }.freeze
      CHECK = { "execute" => 0, "scalar" => 1, "scalar_list" => 1, "one" => 2, "list" => 2 }.freeze

      DECODE_HELPERS = <<~'RS'
        #[allow(dead_code)]
        fn db_decode_mysql_datetime(__raw: ::sqlx::mysql::MySqlValueRef<'_>, __is_date: bool) -> Option<String> {
            let __bytes: &[u8] = <&[u8] as ::sqlx::Decode<'_, ::sqlx::MySql>>::decode(__raw).ok()?;
            if __bytes.len() >= 10 && __bytes.is_ascii() && __bytes[4] == b'-' && __bytes[7] == b'-' {
                return std::str::from_utf8(__bytes).ok().map(|s| s.to_string());
            }
            if __bytes.is_empty() {
                return Some(if __is_date {
                    "0000-00-00".to_string()
                } else {
                    "0000-00-00 00:00:00".to_string()
                });
            }
            if __bytes.len() < 4 {
                return None;
            }
            let __year = u16::from_le_bytes([__bytes[0], __bytes[1]]);
            let __month = __bytes[2];
            let __day = __bytes[3];
            let mut __buf = [0u8; 23];
            __buf[0] = b'0' + ((__year / 1000) % 10) as u8;
            __buf[1] = b'0' + ((__year / 100) % 10) as u8;
            __buf[2] = b'0' + ((__year / 10) % 10) as u8;
            __buf[3] = b'0' + (__year % 10) as u8;
            __buf[4] = b'-';
            __buf[5] = b'0' + (__month / 10) % 10;
            __buf[6] = b'0' + (__month % 10);
            __buf[7] = b'-';
            __buf[8] = b'0' + (__day / 10) % 10;
            __buf[9] = b'0' + (__day % 10);
            if __bytes.len() == 4 || __is_date {
                return std::str::from_utf8(&__buf[..10]).ok().map(|s| s.to_string());
            }
            if __bytes.len() < 7 {
                return None;
            }
            let __hour = __bytes[4];
            let __min = __bytes[5];
            let __sec = __bytes[6];
            __buf[10] = b' ';
            __buf[11] = b'0' + (__hour / 10) % 10;
            __buf[12] = b'0' + (__hour % 10);
            __buf[13] = b':';
            __buf[14] = b'0' + (__min / 10) % 10;
            __buf[15] = b'0' + (__min % 10);
            __buf[16] = b':';
            __buf[17] = b'0' + (__sec / 10) % 10;
            __buf[18] = b'0' + (__sec % 10);
            if __bytes.len() >= 11 {
                let __micros = u32::from_le_bytes([__bytes[7], __bytes[8], __bytes[9], __bytes[10]]);
                if __micros > 0 {
                    let __ms = __micros / 1000;
                    __buf[19] = b'.';
                    __buf[20] = b'0' + ((__ms / 100) % 10) as u8;
                    __buf[21] = b'0' + ((__ms / 10) % 10) as u8;
                    __buf[22] = b'0' + (__ms % 10) as u8;
                    return std::str::from_utf8(&__buf[..23]).ok().map(|s| s.to_string());
                }
            }
            std::str::from_utf8(&__buf[..19]).ok().map(|s| s.to_string())
        }

        #[allow(dead_code)]
        fn db_get_string<'r, I>(__r: &'r ::sqlx::mysql::MySqlRow, __col: I) -> Result<String, ::sqlx::Error>
        where
            I: ::sqlx::ColumnIndex<::sqlx::mysql::MySqlRow> + Copy,
        {
            if let Ok(__raw) = ::sqlx::Row::try_get_raw(__r, __col) {
                if !::sqlx::ValueRef::is_null(&__raw) {
                    let __kind: u8 = {
                        let __ti = ::sqlx::ValueRef::type_info(&__raw);
                        match ::sqlx::TypeInfo::name(&*__ti) {
                            "DATE" => 1,
                            "DATETIME" | "TIMESTAMP" => 2,
                            _ if <String as ::sqlx::Type<::sqlx::MySql>>::compatible(&*__ti) => 3,
                            _ => 0,
                        }
                    };
                    match __kind {
                        1 => {
                            if let Some(__s) = db_decode_mysql_datetime(__raw, true) {
                                return Ok(__s);
                            }
                        }
                        2 => {
                            if let Some(__s) = db_decode_mysql_datetime(__raw, false) {
                                return Ok(__s);
                            }
                        }
                        3 => {
                            if let Ok(__s) = <String as ::sqlx::Decode<'_, ::sqlx::MySql>>::decode(__raw) {
                                return Ok(__s);
                            }
                        }
                        _ => {}
                    }
                }
            }
            ::sqlx::Row::try_get::<String, _>(__r, __col)
        }

        #[allow(dead_code)]
        fn db_get_opt_string<'r, I>(__r: &'r ::sqlx::mysql::MySqlRow, __col: I) -> Result<Option<String>, ::sqlx::Error>
        where
            I: ::sqlx::ColumnIndex<::sqlx::mysql::MySqlRow> + Copy,
        {
            if let Ok(__raw) = ::sqlx::Row::try_get_raw(__r, __col) {
                if ::sqlx::ValueRef::is_null(&__raw) {
                    return Ok(None);
                }
                let __kind: u8 = {
                    let __ti = ::sqlx::ValueRef::type_info(&__raw);
                    match ::sqlx::TypeInfo::name(&*__ti) {
                        "DATE" => 1,
                        "DATETIME" | "TIMESTAMP" => 2,
                        _ if <String as ::sqlx::Type<::sqlx::MySql>>::compatible(&*__ti) => 3,
                        _ => 0,
                    }
                };
                match __kind {
                    1 => {
                        if let Some(__s) = db_decode_mysql_datetime(__raw, true) {
                            return Ok(Some(__s));
                        }
                    }
                    2 => {
                        if let Some(__s) = db_decode_mysql_datetime(__raw, false) {
                            return Ok(Some(__s));
                        }
                    }
                    3 => {
                        if let Ok(__s) = <String as ::sqlx::Decode<'_, ::sqlx::MySql>>::decode(__raw) {
                            return Ok(Some(__s));
                        }
                    }
                    _ => {}
                }
            }
            ::sqlx::Row::try_get::<Option<String>, _>(__r, __col)
        }

        #[allow(dead_code)]
        fn db_get_bool<'r, I>(__r: &'r ::sqlx::mysql::MySqlRow, __col: I) -> Result<bool, ::sqlx::Error>
        where
            I: ::sqlx::ColumnIndex<::sqlx::mysql::MySqlRow> + Copy,
        {
            match ::sqlx::Row::try_get::<bool, _>(__r, __col) {
                Ok(__v) => Ok(__v),
                Err(_) => ::sqlx::Row::try_get::<i64, _>(__r, __col).map(|__n| __n != 0),
            }
        }

        #[allow(dead_code)]
        fn db_get_opt_bool<'r, I>(__r: &'r ::sqlx::mysql::MySqlRow, __col: I) -> Result<Option<bool>, ::sqlx::Error>
        where
            I: ::sqlx::ColumnIndex<::sqlx::mysql::MySqlRow> + Copy,
        {
            match ::sqlx::Row::try_get::<Option<bool>, _>(__r, __col) {
                Ok(__v) => Ok(__v),
                Err(_) => ::sqlx::Row::try_get::<Option<i64>, _>(__r, __col).map(|__o| __o.map(|__n| __n != 0)),
            }
        }

        #[allow(dead_code)]
        fn db_get_f64<'r, I>(__r: &'r ::sqlx::mysql::MySqlRow, __col: I) -> Result<f64, ::sqlx::Error>
        where
            I: ::sqlx::ColumnIndex<::sqlx::mysql::MySqlRow> + Copy,
        {
            match ::sqlx::Row::try_get::<f64, _>(__r, __col) {
                Ok(__v) => Ok(__v),
                Err(_) => ::sqlx::Row::try_get::<i64, _>(__r, __col).map(|__n| __n as f64),
            }
        }

        #[allow(dead_code)]
        fn db_get_opt_f64<'r, I>(__r: &'r ::sqlx::mysql::MySqlRow, __col: I) -> Result<Option<f64>, ::sqlx::Error>
        where
            I: ::sqlx::ColumnIndex<::sqlx::mysql::MySqlRow> + Copy,
        {
            match ::sqlx::Row::try_get::<Option<f64>, _>(__r, __col) {
                Ok(__v) => Ok(__v),
                Err(_) => ::sqlx::Row::try_get::<Option<i64>, _>(__r, __col).map(|__o| __o.map(|__n| __n as f64)),
            }
        }
      RS

      SQL_BATCH_HELPERS = <<~'RS'
        #[allow(dead_code)]
        fn db_split_sql(sql: &str) -> Vec<&str> {
            let bytes = sql.as_bytes();
            let len = bytes.len();
            let mut out = Vec::new();
            let mut start = 0usize;
            let mut i = 0usize;
            let mut has_code = false;
            while i < len {
                match bytes[i] {
                    b'\'' | b'"' | b'`' => {
                        has_code = true;
                        let q = bytes[i];
                        i += 1;
                        while i < len {
                            if bytes[i] == b'\\' && q != b'`' && i + 1 < len {
                                i += 2;
                            } else if bytes[i] == q {
                                if i + 1 < len && bytes[i + 1] == q {
                                    i += 2;
                                } else {
                                    i += 1;
                                    break;
                                }
                            } else {
                                i += 1;
                            }
                        }
                    }
                    b'-' if i + 1 < len && bytes[i + 1] == b'-' => {
                        i += 2;
                        while i < len && bytes[i] != b'\n' {
                            i += 1;
                        }
                    }
                    b'#' => {
                        i += 1;
                        while i < len && bytes[i] != b'\n' {
                            i += 1;
                        }
                    }
                    b'/' if i + 1 < len && bytes[i + 1] == b'*' => {
                        if i + 2 < len && bytes[i + 2] == b'!' {
                            has_code = true;
                        }
                        i += 2;
                        while i + 1 < len && !(bytes[i] == b'*' && bytes[i + 1] == b'/') {
                            i += 1;
                        }
                        i = (i + 2).min(len);
                    }
                    b';' => {
                        let part = sql[start..i].trim();
                        if has_code && !part.is_empty() {
                            out.push(part);
                        }
                        i += 1;
                        start = i;
                        has_code = false;
                    }
                    b => {
                        if !b.is_ascii_whitespace() {
                            has_code = true;
                        }
                        i += 1;
                    }
                }
            }
            let tail = sql[start..].trim();
            if has_code && !tail.is_empty() {
                out.push(tail);
            }
            out
        }

        #[allow(dead_code)]
        async fn db_exec_batch(__conn: &mut ::sqlx::MySqlConnection, __sql: &str) -> Result<(), ::sqlx::Error> {
            for __stmt in db_split_sql(__sql) {
                ::sqlx::Executor::execute(&mut *__conn, __stmt).await?;
            }
            Ok(())
        }
      RS

      module_function

      def deps
        ['sqlx = { version = "0.8", default-features = false, features = ["mysql", "runtime-tokio", "tls-rustls-ring-webpki"] }']
      end

      def start_lines
        ['    if let Err(message) = db_open().await {',
         '        eprintln!("{message}");',
         '        std::process::exit(2);',
         '    }']
      end

      def schema_check_lines
        ['    if std::env::args().nth(1).as_deref() == Some("--schema-check") {',
         '        std::process::exit(db_schema_check().await);',
         '    }']
      end

      # Rewrites :name placeholders outside quotes/comments to MySQL ? and returns [rewritten_sql, ordered_arg_names].
      # Repeated :name placeholders produce repeated entries in ordered_arg_names so each ? is bound in order.
      def rewrite_placeholders(sql)
        phs = Sql.placeholders(sql).select { |p| p.kind == :named }
        order = phs.map(&:name)
        rewritten = sql.dup
        phs.reverse_each do |p|
          rewritten[p.offset, p.name.length + 1] = "?"
        end
        [rewritten, order]
      end

      def items(ir, pub_items: false)
        [*ir["records"].to_a.map { |r| [r, "record `#{r['name']}`", record_lines(r, eq: ir["law_record_eq"], pub_items: pub_items)] },
         [nil, nil, runtime_lines(ir, pub_items: pub_items)],
         *ir["queries"].to_a.map { |q|
           in_tx = ir["queries_in_tx"].to_a.include?(q["name"])
           outside = ir["queries_outside"].to_a.include?(q["name"])
           [q, "#{q['kind']} `#{q['name']}`", statement_lines(q,
                                       in_tx: in_tx,
                                       wrapper: !in_tx || outside,
                                       fills: list_fills(ir, q),
                                       law_only: ir["law_only_queries"].to_a.include?(q["name"]),
                                       profile: ir["profile"] == true,
                                       pub_items: pub_items)]
         }]
      end

      def sql_const(q) = "DB_SQL_#{q['name'].upcase}"

      def sql_consts(q) = q["sqls"] ? q["sqls"].each_index.map { |i| "#{sql_const(q)}_#{i + 1}" } : [sql_const(q)]

      def field_rust(f)
        return "Vec<#{CompositeTypes.object_list_name(f['type'])}>" if f["from"]

        f["optional"] ? "Option<#{RUST.fetch(f['type'])}>" : RUST.fetch(f["type"])
      end

      def row_get_expr(type, optional, col_expr)
        if optional
          case type
          when "string", "time" then "db_get_opt_string(__r, #{col_expr})?"
          when "bool" then "db_get_opt_bool(__r, #{col_expr})?"
          when "f64" then "db_get_opt_f64(__r, #{col_expr})?"
          else "::sqlx::Row::try_get::<Option<#{RUST.fetch(type)}>, _>(__r, #{col_expr})?"
          end
        else
          case type
          when "string", "time" then "db_get_string(__r, #{col_expr})?"
          when "bool" then "db_get_bool(__r, #{col_expr})?"
          when "f64" then "db_get_f64(__r, #{col_expr})?"
          else "::sqlx::Row::try_get::<#{RUST.fetch(type)}, _>(__r, #{col_expr})?"
          end
        end
      end

      def scalar_get_expr(type, optional, row_var)
        if optional
          case type
          when "string", "time" then "db_get_opt_string(#{row_var}, 0usize)"
          when "bool" then "db_get_opt_bool(#{row_var}, 0usize)"
          when "f64" then "db_get_opt_f64(#{row_var}, 0usize)"
          else "::sqlx::Row::try_get::<Option<#{RUST.fetch(type)}>, _>(#{row_var}, 0usize)"
          end
        else
          case type
          when "string", "time" then "db_get_string(#{row_var}, 0usize)"
          when "bool" then "db_get_bool(#{row_var}, 0usize)"
          when "f64" then "db_get_f64(#{row_var}, 0usize)"
          else "::sqlx::Row::try_get::<#{RUST.fetch(type)}, _>(#{row_var}, 0usize)"
          end
        end
      end

      def record_lines(r, eq: false, pub_items: false)
        vis = pub_items ? "pub " : ""
        name = r["name"]
        gets = r["fields"].map do |f|
          if f["from"]
            "#{f['name']}: Vec::new()"
          else
            "#{f['name']}: #{row_get_expr(f['type'], f['optional'], AxumDsl.rstr(f['name']))}"
          end
        end
        ["#[derive(Clone, #{eq ? 'PartialEq, ' : ''}serde::Serialize)]",
         "#{vis}struct #{name} {",
         *r["fields"].map { |f| "    #{vis}#{f['name']}: #{field_rust(f)}," },
         "}",
         "",
         "impl #{name} {",
         "    #{vis}fn from_row(__r: &::sqlx::mysql::MySqlRow) -> Result<#{name}, ::sqlx::Error> {",
         "        Ok(#{name} { #{gets.join(', ')} })",
         "    }",
         *r["methods"].to_a.flat_map { |m| method_lines(m, pub_items: pub_items) },
         "}"]
      end

      def method_lines(m, pub_items: false)
        vis = pub_items ? "pub " : ""
        ret = m["optional"] ? "Option<#{RUST.fetch(m['type'])}>" : RUST.fetch(m["type"])
        ["",
         "    #[allow(dead_code)]",
         "    #{vis}fn #{m['name']}(&self) -> #{ret} {",
         *m["locals"].map { |l| "        #{l}" },
         "        #{m['expr']}",
         "    }"]
      end

      def return_rust(q)
        case q["shape"]
        when "list" then "Vec<#{q['record']}>"
        when "one" then "Option<#{q['record']}>"
        when "scalar" then q["nilable"] ? "Option<#{RUST.fetch(q['type'])}>" : RUST.fetch(q["type"])
        when "scalar_list" then q["nilable"] ? "Vec<Option<#{RUST.fetch(q['type'])}>>" : "Vec<#{RUST.fetch(q['type'])}>"
        else "i64"
        end
      end

      def list_fills(ir, q)
        rec = ir["records"].to_a.find { |r| r["name"] == q["record"] } or return []
        rec["fields"].select { |f| f["from"] }.map do |f|
          sub = ir["queries"].find { |x| x["name"] == f["from"] }
          args = sub["args"].map { |n, t| %w[string time].include?(t) ? "__row.#{n}.clone()" : "__row.#{n}" }
          fill = "__row.#{f['name']} = #{Db.on_name(sub)}(__c#{args.empty? ? '' : ", #{args.join(', ')}"}).await?;"
          f["only_if"] ? "if __row.#{f['only_if']} { #{fill} }" : fill
        end
      end

      def bind_chain(const_name, order, arg_types)
        chain = "::sqlx::query(#{const_name})"
        order.each do |aname|
          expr = %w[string time].include?(arg_types[aname]) ? "&#{aname}" : aname
          chain = "#{chain}.bind(#{expr})"
        end
        chain
      end

      def exec_body_lines(q, consts, orders, arg_types, exec_expr, fills:, on_conn:, foc_const: nil, foc_order: nil, chk_consts: [], chk_orders: [])
        kind = AxumDsl.rstr(q["kind"])
        name = AxumDsl.rstr(q["name"])
        rec = q["record"]
        case q["shape"]
        when "list"
          query_expr = bind_chain(consts.first, orders.first, arg_types)
          lines = [
            "let __rows = #{query_expr}.fetch_all(#{exec_expr}).await.map_err(|e| db_error_from_mysql(#{kind}, #{name}, e))?;",
            "let mut __out = Vec::with_capacity(__rows.len());",
            "for __r in &__rows {",
            "    __out.push(#{rec}::from_row(__r).map_err(|e| db_error_from_mysql(#{kind}, #{name}, e))?);",
            "}"
          ]
          unless fills.empty?
            lines << "for __row in __out.iter_mut() {"
            lines.concat(fills.map { |l| "    #{l}" })
            lines << "}"
          end
          lines << "Ok(__out)"
          lines
        when "one"
          query_expr = bind_chain(consts.first, orders.first, arg_types)
          target = on_conn ? "&mut *__c" : exec_expr
          if foc_const
            ins_expr = bind_chain(foc_const, foc_order, arg_types)
            lines = [
              "let mut __row_opt = #{query_expr}.fetch_optional(#{target}).await.map_err(|e| db_error_from_mysql(#{kind}, #{name}, e))?;",
              "if __row_opt.is_none() {",
              "    #{ins_expr}.execute(#{target}).await.map_err(|e| db_error_from_mysql(#{kind}, #{name}, e))?;",
              "    __row_opt = #{query_expr}.fetch_optional(#{target}).await.map_err(|e| db_error_from_mysql(#{kind}, #{name}, e))?;",
              "}",
              "let #{fills.empty? ? '' : 'mut '}__out = match __row_opt {",
              "    Some(__r) => Some(#{rec}::from_row(&__r).map_err(|e| db_error_from_mysql(#{kind}, #{name}, e))?),",
              "    None => None,",
              "};"
            ]
          else
            lines = [
              "let __row_opt = #{query_expr}.fetch_optional(#{exec_expr}).await.map_err(|e| db_error_from_mysql(#{kind}, #{name}, e))?;",
              "let #{fills.empty? ? '' : 'mut '}__out = match __row_opt {",
              "    Some(__r) => Some(#{rec}::from_row(&__r).map_err(|e| db_error_from_mysql(#{kind}, #{name}, e))?),",
              "    None => None,",
              "};"
            ]
          end
          unless fills.empty?
            lines << "if let Some(__row) = __out.as_mut() {"
            lines.concat(fills.map { |l| "    #{l}" })
            lines << "}"
          end
          lines << "Ok(__out)"
          lines
        when "scalar"
          query_expr = bind_chain(consts.first, orders.first, arg_types)
          if q["mysql_last_insert_id"]
            ["let __res = #{query_expr}.execute(#{exec_expr}).await.map_err(|e| db_error_from_mysql(#{kind}, #{name}, e))?;",
             "Ok(__res.last_insert_id() as i64)"]
          elsif q["nilable"]
            ["let __row_opt = #{query_expr}.fetch_optional(#{exec_expr}).await.map_err(|e| db_error_from_mysql(#{kind}, #{name}, e))?;",
             "match __row_opt {",
             "    Some(__r) => #{scalar_get_expr(q['type'], true, '&__r')}.map_err(|e| db_error_from_mysql(#{kind}, #{name}, e)),",
             "    None => Ok(None),",
             "}"]
          else
            ["let __r = #{query_expr}.fetch_one(#{exec_expr}).await.map_err(|e| db_error_from_mysql(#{kind}, #{name}, e))?;",
             "#{scalar_get_expr(q['type'], false, '&__r')}.map_err(|e| db_error_from_mysql(#{kind}, #{name}, e))"]
          end
        when "scalar_list"
          query_expr = bind_chain(consts.first, orders.first, arg_types)
          [
            "let __rows = #{query_expr}.fetch_all(#{exec_expr}).await.map_err(|e| db_error_from_mysql(#{kind}, #{name}, e))?;",
            "let mut __out = Vec::with_capacity(__rows.len());",
            "for __r in &__rows {",
            "    __out.push(#{scalar_get_expr(q['type'], q['nilable'], '__r')}.map_err(|e| db_error_from_mysql(#{kind}, #{name}, e))?);",
            "}",
            "Ok(__out)"
          ]
        else
          lines = []
          q["restrict_checks"].to_a.each_with_index do |chk, ci|
            qexpr = bind_chain(chk_consts[ci], chk_orders[ci], arg_types)
            target = on_conn ? "&mut *__c" : exec_expr
            mode = (chk["mode"] || chk[:mode]).to_s
            msg = chk["error_message"] || chk[:error_message] || "Cannot delete record because dependent records exist"
            err_expr = mode == "restrict_with_exception" ? "AppError::Runtime(#{AxumDsl.rstr(msg)}.to_string())" : "AppError::RecordInvalid(#{AxumDsl.rstr(msg)}.to_string())"
            lines << "{ let __r = #{qexpr}.fetch_one(#{target}).await.map_err(|e| db_error_from_mysql(#{kind}, #{name}, e))?;"
            lines << "  let __exists = #{scalar_get_expr('bool', false, '&__r')}.map_err(|e| db_error_from_mysql(#{kind}, #{name}, e))?;"
            lines << "  if __exists { return Err(#{err_expr}); } }"
          end
          consts[0...-1].each_with_index do |c, ci|
            qexpr = bind_chain(c, orders[ci], arg_types)
            target = on_conn ? "&mut *__c" : exec_expr
            lines << "#{qexpr}.execute(#{target}).await.map_err(|e| db_error_from_mysql(#{kind}, #{name}, e))?;"
          end
          last_expr = bind_chain(consts.last, orders.last, arg_types)
          target = on_conn ? "&mut *__c" : exec_expr
          lines << "let __res = #{last_expr}.execute(#{target}).await.map_err(|e| db_error_from_mysql(#{kind}, #{name}, e))?;"
          lines << "Ok(__res.rows_affected() as i64)"
          lines
        end
      end

      def statement_lines(q, in_tx: false, wrapper: true, fills: [], law_only: false, profile: false, pub_items: false)
        vis = pub_items ? "pub " : ""
        params = q["args"].map { |n, t| "#{n}: #{RUST.fetch(t)}" }.join(", ")
        arg_types = q["args"].to_h
        raw_sqls = q["sqls"] || [q["sql"]]
        rewritten_pairs = raw_sqls.map { |s| rewrite_placeholders(s) }
        sql_texts = rewritten_pairs.map(&:first)
        orders = rewritten_pairs.map(&:last)
        consts = sql_consts(q)

        foc = q["find_or_create"]
        foc_const = foc ? "#{sql_const(q)}_INSERT" : nil
        foc_sql, foc_order = foc ? rewrite_placeholders(foc["insert_sql"]) : [nil, nil]
        rchecks = q["restrict_checks"].to_a
        chk_consts = rchecks.each_index.map { |ci| "#{sql_const(q)}_CHECK_#{ci + 1}" }
        chk_pairs = rchecks.map { |c| rewrite_placeholders(c["sql"] || c[:sql]) }
        chk_sqls = chk_pairs.map(&:first)
        chk_orders = chk_pairs.map(&:last)

        all_used = (orders + (foc_order ? [foc_order] : []) + chk_orders).flatten.uniq
        unused_args = q["args"].map(&:first) - all_used
        unused_line = unused_args.empty? ? [] : ["    let _ = (#{unused_args.map { |u| "&#{u}" }.join(', ')});"]
        args_pass = q["args"].map(&:first).join(", ")

        lines = consts.zip(sql_texts).map { |c, sql| "#{vis}const #{c}: &str = #{AxumDsl.rstr(sql)};" }
        lines << "#{vis}const #{foc_const}: &str = #{AxumDsl.rstr(foc_sql)};" if foc
        chk_consts.zip(chk_sqls).each { |c, sql| lines << "#{vis}const #{c}: &str = #{AxumDsl.rstr(sql)};" }

        needs_on = in_tx || !fills.empty? || !q["sqls"].nil? || !foc.nil? || !rchecks.empty?
        if needs_on
          on_body = exec_body_lines(q, consts, orders, arg_types, "&mut *__c", fills: fills, on_conn: true, foc_const: foc_const, foc_order: foc_order, chk_consts: chk_consts, chk_orders: chk_orders)
          if profile
            on_body = [
              "::tracing::Instrument::instrument(",
              "    async move {",
              *on_body.map { |l| "        #{l}" },
              "    },",
              "    ::tracing::info_span!(target: \"profile\", \"sql\", stmt = #{AxumDsl.rstr(q['name'])}),",
              ").await"
            ]
          end
          lines += ["",
                    "#{vis}async fn #{Db.on_name(q)}(__c: &mut ::sqlx::MySqlConnection#{params.empty? ? '' : ", #{params}"}) -> Result<#{return_rust(q)}, AppError> {",
                    *unused_line,
                    *on_body.map { |l| "    #{l}" },
                    "}"]
        end

        if wrapper
          kind = AxumDsl.rstr(q["kind"])
          name = AxumDsl.rstr(q["name"])
          wrap_body =
            if needs_on
              ["let mut __conn = db_pool().acquire().await.map_err(|e| db_error_from_mysql(#{kind}, #{name}, e))?;",
               "#{Db.on_name(q)}(&mut *__conn#{args_pass.empty? ? '' : ", #{args_pass}"}).await"]
            else
              exec_body_lines(q, consts, orders, arg_types, "db_pool()", fills: [], on_conn: false)
            end
          if profile
            wrap_body = [
              "::tracing::Instrument::instrument(",
              "    async move {",
              *wrap_body.map { |l| "        #{l}" },
              "    },",
              "    ::tracing::info_span!(target: \"profile\", \"db.query\", stmt = #{name}),",
              ").await"
            ]
          end
          lines += ["",
                    *(law_only ? ["#[cfg_attr(not(test), allow(dead_code))]"] : []),
                    "#{vis}async fn #{Db.fn_name(q)}(#{params}) -> Result<#{return_rust(q)}, AppError> {",
                    *hash_lines(q),
                    *(needs_on ? [] : unused_line),
                    *wrap_body.map { |l| "    #{l}" },
                    "}"]
        end

        lines
      end

      def hash_lines(q)
        q["hashed_args"].to_a.flat_map do |n|
          if q["validate_password"]
            ["    if #{n}.is_empty() {",
             "        return Err(AppError::RecordInvalid(#{AxumDsl.rstr(Db.blank_message(q['validate_password']))}.to_string()));",
             "    }",
             "    let #{n} = axum_dsl_bcrypt_hash(#{n}).await?;"]
          else
            ["    let #{n} = if #{n}.is_empty() { String::new() } else { axum_dsl_bcrypt_hash(#{n}).await? };"]
          end
        end
      end

      def runtime_lines(ir, pub_items: false)
        vis = pub_items ? "pub " : ""
        db = ir["database"]
        queries = ir["queries"].to_a
        prof = ir["profile"] == true
        migrations = ir["migrations"]
        schema_sql = ir["schema_sql"]
        has_records = queries.any? { |q| !q["mysql_last_insert_id"] && CHECK.fetch(q["shape"]) == 2 }
        needs_startup_conn = (schema_sql && !schema_sql.empty?) || !migrations.nil? || !queries.empty?
        pool_default = db["pool"] || 32

        url_lines =
          if db["env"] && db["url"]
            ["    match std::env::var(#{AxumDsl.rstr(db['env'])}) {",
             "        Ok(v) if !v.trim().is_empty() => Ok(v),",
             "        _ => Ok(#{AxumDsl.rstr(db['url'])}.to_string()),",
             "    }"]
          elsif db["env"]
            ["    match std::env::var(#{AxumDsl.rstr(db['env'])}) {",
             "        Ok(v) if !v.trim().is_empty() => Ok(v),",
             "        _ => Err(format!(\"database: environment variable {} is not set or empty\", #{AxumDsl.rstr(db['env'])})),",
             "    }"]
          else
            ["    Ok(#{AxumDsl.rstr(db['url'])}.to_string())"]
          end

        [
          "// the database (database :mysql): sqlx MySqlPool, startup schema/migrations/statement checks, and typed row decoders",
          "static DB_POOL: std::sync::OnceLock<::sqlx::MySqlPool> = std::sync::OnceLock::new();",
          "",
          "fn db_pool() -> &'static ::sqlx::MySqlPool {",
          '    DB_POOL.get().expect("the database is opened before the router serves")',
          "}",
          "",
          "fn db_url() -> Result<String, String> {",
          *url_lines,
          "}",
          "",
          "fn db_pool_size() -> u32 {",
          '    std::env::var("DATABASE_POOL")',
          "        .ok()",
          "        .and_then(|v| v.trim().parse::<u32>().ok())",
          "        .filter(|&n| n >= 1)",
          "        .unwrap_or(#{pool_default}u32)",
          "}",
          "",
          "fn db_error_from_mysql(kind: &str, name: &str, e: ::sqlx::Error) -> AppError {",
          "    if let ::sqlx::Error::Database(ref db_err) = e {",
          "        if db_err.is_unique_violation() {",
          '            return AppError::RecordNotUnique(format!("{kind} `{name}`: {e}"));',
          "        }",
          "    }",
          '    AppError::Other(format!("{kind} `{name}`: {e}"))',
          "}",
          "",
          *DECODE_HELPERS.lines.map(&:chomp),
          "",
          *SQL_BATCH_HELPERS.lines.map(&:chomp),
          "",
          *(ir["transactions"] ? transaction_lines(prof, pub_items: pub_items) : []),
          *schema_sql_lines(schema_sql, pub_items: pub_items),
          *migration_lines(migrations, pub_items: pub_items),
          *statement_table(queries, pub_items: pub_items),
          *startup_helper_lines(schema_sql, migrations, queries, has_records),
          "#{vis}async fn db_open() -> Result<(), String> {",
          "    let url = db_url()?;",
          "    let __pool = ::sqlx::mysql::MySqlPoolOptions::new()",
          "        .max_connections(db_pool_size())",
          "        .test_before_acquire(false)",
          "        .connect(&url)",
          "        .await",
          '        .map_err(|e| format!("database: cannot connect to MySQL: {e}"))?;',
          *(needs_startup_conn ? [
            "    {",
            "        let mut __conn = __pool",
            "            .acquire()",
            "            .await",
            '            .map_err(|e| format!("database: cannot acquire startup connection: {e}"))?;',
            *(schema_sql && !schema_sql.empty? ? ["        db_apply_schema(&mut *__conn).await?;"] : []),
            *(migrations ? ["        db_apply_migrations(&mut *__conn).await?;"] : []),
            *(queries.empty? ? [] : ["        db_check_statements(&mut *__conn).await?;"]),
            "    }"
          ] : []),
          "    let _ = DB_POOL.set(__pool);",
          "    Ok(())",
          "}",
          "",
          "#{vis}async fn db_schema_check() -> i32 {",
          "    let url = match db_url() {",
          "        Ok(u) => u,",
          "        Err(message) => {",
          '            eprintln!("{message}");',
          "            return 2;",
          "        }",
          "    };",
          "    let __pool = match ::sqlx::mysql::MySqlPoolOptions::new().max_connections(1).connect(&url).await {",
          "        Ok(p) => p,",
          "        Err(e) => {",
          '            eprintln!("database: cannot connect to MySQL: {e}");',
          "            return 2;",
          "        }",
          "    };",
          *(needs_startup_conn ? [
            "    let mut __conn = match __pool.acquire().await {",
            "        Ok(c) => c,",
            "        Err(e) => {",
            '            eprintln!("database: cannot acquire MySQL connection: {e}");',
            "            return 2;",
            "        }",
            "    };"
          ] : []),
          *((schema_sql && !schema_sql.empty?) || migrations ? [
            '    if std::env::var("SCHEMA_CHECK_MIGRATE").ok().as_deref() == Some("1") {',
            *(schema_sql && !schema_sql.empty? ? [
              "        if let Err(message) = db_apply_schema(&mut *__conn).await {",
              '            eprintln!("{message}");',
              "            return 2;",
              "        }"
            ] : []),
            *(migrations ? [
              "        if let Err(message) = db_apply_migrations(&mut *__conn).await {",
              '            eprintln!("{message}");',
              "            return 2;",
              "        }"
            ] : []),
            "    }"
          ] : []),
          *(if queries.empty?
              ['    println!("schema-check: ok, 0 statement(s) prepared");',
               "    0"]
            else
              ["    match db_check_statements(&mut *__conn).await {",
               "        Ok(()) => {",
               '            println!("schema-check: ok, {} statement(s) prepared", DB_STATEMENTS.len());',
               "            0",
               "        }",
               "        Err(message) => {",
               '            eprintln!("{message}");',
               "            2",
               "        }",
               "    }"]
            end),
          "}",
          "",
          "#{vis}fn db_console(_arg: Option<String>) -> i32 {",
          '    eprintln!("console: --console is currently SQLite-only");',
          "    2",
          "}",
          *(has_records ? ["", *columns_fn] : [])
        ]
      end

      def transaction_lines(prof = false, pub_items: false)
        vis = pub_items ? "pub " : ""
        body = [
          "let mut __tx = db_pool()",
          "    .begin()",
          "    .await",
          '    .map_err(|e| db_error_from_mysql("transaction", name, e))?;',
          "match work(&mut *__tx).await {",
          "    Ok(__out) => {",
          "        __tx.commit()",
          "            .await",
          '            .map_err(|e| db_error_from_mysql("transaction", name, e))?;',
          "        Ok(__out)",
          "    }",
          "    Err(__err) => {",
          "        let _ = __tx.rollback().await;",
          "        Err(__err)",
          "    }",
          "}"
        ]
        wrapped =
          if prof
            ["    ::tracing::Instrument::instrument(",
             "        async move {",
             *body.map { |l| "            #{l}" },
             "        },",
             '        ::tracing::info_span!(target: "profile", "db.tx", stmt = name),',
             "    ).await"]
          else
            body.map { |l| "    #{l}" }
          end
        [
          "#{vis}type DbTxConn = ::sqlx::MySqlConnection;",
          "",
          "#{vis}async fn db_tx<T, F>(name: &'static str, work: F) -> Result<T, AppError>",
          "where",
          "    T: Send + 'static,",
          "    F: for<'a> FnOnce(&'a mut ::sqlx::MySqlConnection) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<T, AppError>> + Send + 'a>>,",
          "{",
          *wrapped,
          "}",
          ""
        ]
      end

      def schema_sql_lines(schema_sql, pub_items: false)
        return [] unless schema_sql && !schema_sql.empty?

        vis = pub_items ? "pub " : ""
        ["#{vis}const DB_SCHEMA_SQL: &str = #{AxumDsl.rstr(schema_sql)};", ""]
      end

      def migration_lines(migrations, pub_items: false)
        return [] unless migrations

        vis = pub_items ? "pub " : ""
        rows = migrations["files"].map do |m|
          "    (#{AxumDsl.rstr(m['file'])}, #{AxumDsl.rstr(m['sha256'])}, #{AxumDsl.rstr(m['sql'])}),"
        end
        ["#{vis}const DB_MIGRATIONS: &[(&str, &str, &str)] = &[", *rows, "];", ""]
      end

      def statement_table(queries, pub_items: false)
        return [] if queries.empty?

        vis = pub_items ? "pub " : ""
        rows = queries.flat_map do |q|
          fields = (q["fields"] || []).map { |f| AxumDsl.rstr(f) }.join(", ")
          check_code = q["mysql_last_insert_id"] ? 0 : CHECK.fetch(q["shape"])
          sql_consts(q).map do |c|
            "    (#{AxumDsl.rstr(q['name'])}, #{AxumDsl.rstr(q['at'])}, #{c}, #{check_code}, &[#{fields}]),"
          end
        end
        ["#{vis}const DB_STATEMENTS: &[(&str, &str, &str, u8, &[&str])] = &[", *rows, "];", ""]
      end

      def startup_helper_lines(schema_sql, migrations, queries, has_records)
        out = []
        if schema_sql && !schema_sql.empty?
          out += [
            "async fn db_apply_schema(__conn: &mut ::sqlx::MySqlConnection) -> Result<(), String> {",
            "    db_exec_batch(__conn, DB_SCHEMA_SQL)",
            "        .await",
            '        .map_err(|e| format!("database: cannot apply schema.rb DDL: {e}"))?;',
            "    Ok(())",
            "}",
            ""
          ]
        end
        if migrations
          out += [
            "async fn db_apply_migrations(__conn: &mut ::sqlx::MySqlConnection) -> Result<(), String> {",
            "    ::sqlx::Executor::execute(",
            "        &mut *__conn,",
            '        "CREATE TABLE IF NOT EXISTS schema_migrations (file VARCHAR(255) PRIMARY KEY, sha256 VARCHAR(64) NOT NULL) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4",',
            "    )",
            "    .await",
            '    .map_err(|e| format!("database: cannot create schema_migrations: {e}"))?;',
            "    for &(__file, __sha, __sql) in DB_MIGRATIONS {",
            '        let __done: Option<String> = ::sqlx::query("SELECT sha256 FROM schema_migrations WHERE file = ?")',
            "            .bind(__file)",
            "            .fetch_optional(&mut *__conn)",
            "            .await",
            '            .map_err(|e| format!("migration {__file}: {e}"))?',
            "            .map(|__r| ::sqlx::Row::try_get::<String, _>(&__r, 0))",
            "            .transpose()",
            '            .map_err(|e| format!("migration {__file}: {e}"))?;',
            "        match __done {",
            "            Some(__applied) if __applied == __sha => continue,",
            "            Some(__applied) => {",
            "                return Err(format!(",
            '                    "migration {__file} was changed after it was applied: the database recorded sha256 {__applied}, the file now has {__sha}; add a new migration instead of editing an applied one"',
            "                ));",
            "            }",
            "            None => {}",
            "        }",
            "        db_exec_batch(&mut *__conn, __sql)",
            "            .await",
            '            .map_err(|e| format!("migration {__file}: {e}"))?;',
            '        ::sqlx::query("INSERT INTO schema_migrations (file, sha256) VALUES (?, ?)")',
            "            .bind(__file)",
            "            .bind(__sha)",
            "            .execute(&mut *__conn)",
            "            .await",
            '            .map_err(|e| format!("migration {__file}: {e}"))?;',
            "    }",
            "    Ok(())",
            "}",
            ""
          ]
        end
        unless queries.empty?
          has_scalar = queries.any? { |q| !q["mysql_last_insert_id"] && CHECK.fetch(q["shape"]) == 1 }
          arms = []
          if has_scalar
            arms << '            1 if ::sqlx::Statement::columns(&__stmt).is_empty() => {'
            arms << '                return Err(format!("{__at}: query `{__name}` returns no columns, but it is declared to return a single value"));'
            arms << '            }'
          end
          if has_records
            arms << '            2 => {'
            arms << '                let __got: Vec<String> = ::sqlx::Statement::columns(&__stmt).iter().map(|__c| ::sqlx::Column::name(__c).to_string()).collect();'
            arms << '                db_columns(__at, __name, &__got, __fields)?;'
            arms << '            }'
          end
          out += [
            "async fn db_check_statements(__conn: &mut ::sqlx::MySqlConnection) -> Result<(), String> {",
            "    for &(__name, __at, __sql, __check, __fields) in DB_STATEMENTS {",
            "        let __stmt = ::sqlx::Executor::prepare(&mut *__conn, __sql)",
            "            .await",
            '            .map_err(|e| format!("{__at}: query `{__name}`: {e}"))?;',
            "        match __check {",
            *arms,
            "            _ => {}",
            "        }",
            "    }",
            "    Ok(())",
            "}",
            ""
          ]
        end
        out
      end

      def columns_fn
        [
          "fn db_columns(at: &str, name: &str, got: &[String], fields: &[&str]) -> Result<(), String> {",
          "    let missing: Vec<&str> = fields.iter().copied().filter(|f| !got.iter().any(|g| g == f)).collect();",
          "    let extra: Vec<&str> = got.iter().map(|g| g.as_str()).filter(|g| !fields.contains(g)).collect();",
          "    if missing.is_empty() && extra.is_empty() {",
          "        return Ok(());",
          "    }",
          "    Err(format!(",
          '        "{at}: query `{name}` does not select the columns of its record: missing {missing:?}, not a field {extra:?}"',
          "    ))",
          "}"
        ]
      end
    end
  end
end
