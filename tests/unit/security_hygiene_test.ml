let contains ~needle haystack =
  let needle_length = String.length needle in
  let rec loop index =
    if index + needle_length > String.length haystack then false
    else if String.sub haystack index needle_length = needle then true
    else loop (index + 1)
  in
  needle_length = 0 || loop 0

let read_file path =
  let channel = open_in_bin path in
  Fun.protect
    ~finally:(fun () -> close_in_noerr channel)
    (fun () -> really_input_string channel (in_channel_length channel))

let project_root () =
  let rec ascend path candidate =
    let candidate =
      if Sys.file_exists (Filename.concat path "dune-project") then Some path
      else candidate
    in
    let parent = Filename.dirname path in
    if parent = path then Option.value ~default:(Sys.getcwd ()) candidate
    else ascend parent candidate
  in
  ascend (Sys.getcwd ()) None

let b64url value =
  let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/" in
  let output = Buffer.create ((String.length value + 2) / 3 * 4) in
  let get index = Char.code value.[index] in
  let rec loop index =
    if index >= String.length value then ()
    else
      let remaining = String.length value - index in
      let a = get index in
      let b = if remaining > 1 then get (index + 1) else 0 in
      let c = if remaining > 2 then get (index + 2) else 0 in
      Buffer.add_char output alphabet.[a lsr 2];
      Buffer.add_char output alphabet.[((a land 3) lsl 4) lor (b lsr 4)];
      if remaining > 1 then
        Buffer.add_char output alphabet.[((b land 15) lsl 2) lor (c lsr 6)];
      if remaining > 2 then Buffer.add_char output alphabet.[c land 63];
      loop (index + 3)
  in
  loop 0;
  Buffer.contents output
  |> String.map (function '+' -> '-' | '/' -> '_' | ch -> ch)

let test_webhook_empty_secret_and_signature () =
  let body = "{\"event_type\":\"bid_updated\"}" in
  let empty_sig = Integration_protocol.webhook_signature ~secret:"" ~body in
  Alcotest.(check bool) "empty secret rejected" false
    (Integration_protocol.verify_webhook ~secret:"" ~body ~signature:empty_sig);
  Alcotest.(check bool) "empty signature rejected" false
    (Integration_protocol.verify_webhook ~secret:"valid-secret" ~body ~signature:"");
  let valid_sig = Integration_protocol.webhook_signature ~secret:"valid-secret" ~body in
  Alcotest.(check bool) "valid signature accepted" true
    (Integration_protocol.verify_webhook ~secret:"valid-secret" ~body ~signature:valid_sig)

let test_jwt_hardening () =
  let secret = "jwt-test-secret-must-be-strong-enough" in
  let valid =
    Jwt_session.issue ~secret ~tenant_id:"tenant-1" ~user_id:"user-1"
      ~role:"tenant_admin" ~ttl_seconds:60
  in
  Alcotest.(check bool) "valid token accepted" true
    (Result.is_ok (Jwt_session.verify ~secret ~token:valid));
  Alcotest.(check bool) "empty secret rejected" true
    (Result.is_error (Jwt_session.verify ~secret:"" ~token:valid));
  let forged_alg_header = b64url "{\"alg\":\"none\",\"typ\":\"JWT\"}" in
  let payload =
    b64url
      (Printf.sprintf
         "{\"tenant_id\":\"tenant-1\",\"user_id\":\"user-1\",\"role\":\"tenant_admin\",\"exp\":%f}"
         (Unix.gettimeofday () +. 60.))
  in
  let unsigned = forged_alg_header ^ "." ^ payload in
  let forged_sig =
    Digestif.SHA256.hmac_string ~key:secret unsigned |> Digestif.SHA256.to_hex
  in
  Alcotest.(check bool) "non-HS256 alg rejected even when HMAC matches" true
    (Result.is_error
       (Jwt_session.verify ~secret ~token:(unsigned ^ "." ^ forged_sig)));
  Alcotest.(check bool) "oversized token rejected" true
    (Result.is_error
       (Jwt_session.verify ~secret ~token:(String.make 5000 'a')))

let test_http_client_uri_and_header_guards () =
  let bad_uris =
    [
      ("raw CRLF host", Uri.make ~scheme:"http" ~host:"evil.com\r\n" ~path:"/path" ());
      ("encoded CRLF host", Uri.of_string "http://evil.com%0d%0a/path");
      ("userinfo", Uri.of_string "http://user:pass@example.com/path");
      ("raw CRLF path", Uri.make ~scheme:"http" ~host:"example.com" ~path:"/path\r\ninjected" ());
      ("encoded CRLF path", Uri.of_string "http://example.com/path%0d%0ainjected");
      ("raw CRLF query", Uri.make ~scheme:"http" ~host:"example.com" ~path:"/path" ~query:[ ("a", [ "1\r\n2" ]) ] ());
      ("encoded CRLF query", Uri.of_string "http://example.com/path?a=1%0d%0a2");
      ("encoded NUL query", Uri.of_string "http://example.com/path?a=1%002");
      ("ftp scheme", Uri.of_string "ftp://example.com/path");
    ]
  in
  List.iter
    (fun (label, uri) ->
      Alcotest.(check bool) ("rejected uri " ^ label) true
        (Result.is_error (Http_client.request ~meth:`GET ~uri ())))
    bad_uris;
  Alcotest.(check bool) "NUL header value rejected" true
    (Result.is_error
       (Http_client.request ~meth:`GET
          ~uri:(Uri.of_string "https://example.com/api")
          ~headers:[ ("X-Test", "ok\000bad") ] ()))

let test_clearing_size_bounds_and_order () =
  let policy =
    Model_builder.
      { max_service_risk_milli = 200; max_carrier_share_milli = 1_000;
        reserve_behavior = "hard_reject" }
  in
  let loads =
    List.init 5_001 (fun i ->
        Model_builder.{ id = Printf.sprintf "load-%05d" i; reserve_cents = 100; equipment = "dry_van" })
  in
  let model = Model_builder.make ~loads ~bids:[] ~policy in
  let evidence =
    Capability_registry.production ~backend:"minizinc" ~version:"2.8.7"
      ~terminal_status:"OPTIMAL_SOLUTION" ~input_hash:model.input_hash
      ~output_hash:"out-hash"
    |> Result.get_ok
  in
  (match Clearing_service.clear model ~evidence:(Some evidence) with
   | Clearing_service.Infeasible { reasons = [ "MODEL_SIZE_LIMIT_EXCEEDED" ]; _ } -> ()
   | _ -> Alcotest.fail "oversized clearing model must fail closed");
  let two_loads =
    [
      Model_builder.{ id = "load-1"; reserve_cents = 100; equipment = "dry_van" };
      Model_builder.{ id = "load-2"; reserve_cents = 100; equipment = "dry_van" };
    ]
  in
  let bids =
    [
      Model_builder.{ id = "bid-1a"; load_id = "load-1"; carrier_id = "c1"; amount_cents = 110; service_score_milli = 900; capacity_units = 1 };
      Model_builder.{ id = "bid-1b"; load_id = "load-1"; carrier_id = "c2"; amount_cents = 120; service_score_milli = 900; capacity_units = 1 };
      Model_builder.{ id = "bid-2a"; load_id = "load-2"; carrier_id = "c1"; amount_cents = 130; service_score_milli = 900; capacity_units = 1 };
      Model_builder.{ id = "bid-2b"; load_id = "load-2"; carrier_id = "c2"; amount_cents = 140; service_score_milli = 900; capacity_units = 1 };
    ]
  in
  let small_model = Model_builder.make ~loads:two_loads ~bids ~policy in
  let small_evidence =
    Capability_registry.production ~backend:"minizinc" ~version:"2.8.7"
      ~terminal_status:"OPTIMAL_SOLUTION" ~input_hash:small_model.input_hash
      ~output_hash:"out-hash-small"
    |> Result.get_ok
  in
  match Clearing_service.clear small_model ~evidence:(Some small_evidence) with
  | Clearing_service.Feasible { awards; rejections; _ } ->
      Alcotest.(check (list string)) "awarded bids" [ "bid-1a"; "bid-2a" ]
        (List.map (fun (a : Clearing_service.award) -> a.bid_id) awards);
      Alcotest.(check (list string)) "rejected bids ordered per load"
        [ "bid-1b"; "bid-2b" ]
        (List.map (fun (r : Clearing_service.rejection) -> r.bid_id) rejections)
  | _ -> Alcotest.fail "small feasible model should succeed"

let test_solver_execution_timeout_bounds () =
  let runner = Process_runner.create ~allowed_env:[] in
  List.iter
    (fun bad_timeout ->
      let result =
        Lwt_main.run
          (Solver_execution.run runner ~executable:"/usr/bin/minizinc"
             ~model_path:"/nonexistent.mzn" ~data_path:"/nonexistent.dzn"
             ~timeout:bad_timeout)
      in
      Alcotest.(check (result reject string)) "invalid timeout rejected"
        (Error "SOLVER_TIMEOUT_INVALID") result)
    [ 0.; -5.; Float.nan; Float.infinity; 3_601. ]

let test_csv_formula_injection_neutralized () =
  let report =
    {
      Report_renderer.auction_id = "auction-1";
      tenant_id = "tenant-1";
      awards =
        [
          ("=CMD|' /C calc'!A0", "+carrier-1", 100);
          ("-load-2", "@carrier-2", 200);
          (" =CMD|' /C calc'!A0", "  +1+1", 250);
          ("\n=1+1", "\t-2", 275);
          ("normal-load", "normal-carrier", 300);
        ];
      generated_at = "2026-12-29T00:00:00Z";
    }
  in
  let csv = Report_renderer.render_csv ~viewer:Report_renderer.Operator report |> Result.get_ok in
  Alcotest.(check bool) "leading = neutralized" true (contains ~needle:"\"'=CMD|' /C calc'!A0\"" csv);
  Alcotest.(check bool) "leading + neutralized" true (contains ~needle:"\"'+carrier-1\"" csv);
  Alcotest.(check bool) "leading - neutralized" true (contains ~needle:"\"'-load-2\"" csv);
  Alcotest.(check bool) "leading @ neutralized" true (contains ~needle:"\"'@carrier-2\"" csv);
  Alcotest.(check bool) "leading space then = neutralized" true (contains ~needle:"\"' =CMD|' /C calc'!A0\"" csv);
  Alcotest.(check bool) "leading spaces then + neutralized" true (contains ~needle:"\"'  +1+1\"" csv);
  Alcotest.(check bool) "leading newline then = neutralized" true (contains ~needle:"\"'\n=1+1\"" csv);
  Alcotest.(check bool) "leading tab neutralized" true (contains ~needle:"\"'\t-2\"" csv);
  Alcotest.(check bool) "normal cell untouched" true (contains ~needle:"\"normal-load\",\"normal-carrier\",300" csv)

let test_console_page_xss_escaping () =
  let xss_id = "\"><script>alert(1)</script>" in
  let detail_html = Console_page.html_for_path ("/auctions/" ^ xss_id) in
  Alcotest.(check bool) "raw script tag absent in detail html" false
    (contains ~needle:"<script>alert(1)</script>" detail_html);
  Alcotest.(check bool) "escaped script tag present in detail html" true
    (contains ~needle:"&lt;script&gt;alert(1)&lt;/script&gt;" detail_html);
  let list_html = Console_page.html_for_path "/auctions" in
  Alcotest.(check bool) "auction list script avoids innerHTML" false
    (contains ~needle:"row.innerHTML" list_html);
  Alcotest.(check bool) "auction list script uses encodeURIComponent" true
    (contains ~needle:"encodeURIComponent" list_html)

let test_import_validation_bounds () =
  let ctx =
    { Import_validation.carrier_ids = [ "c1" ]; suspended_carrier_ids = [];
      lane_ids = [ "l1" ]; load_ids = [ "ld1" ] }
  in
  let oversized_rows =
    List.init 50_001 (fun _ -> `Assoc [ ("load_id", `String "ld1") ])
  in
  let res = Import_validation.validate_json_rows ~resource_type:"bids" ~context:ctx oversized_rows in
  Alcotest.(check string) "oversized json import quarantined" "quarantined" res.status;
  let has_limit_code =
    List.exists
      (fun error ->
        Yojson.Safe.Util.(member "error_code" error = `String "IMPORT_LIMIT_EXCEEDED"))
      res.errors
  in
  Alcotest.(check bool) "limit exceeded error emitted" true has_limit_code

let test_server_http_guard_path_and_rate () =
  Alcotest.(check string) "double slash normalized"
    "/api/tenants/register"
    (Server_http_guard.path_of_target "//api/tenants/register");
  Alcotest.(check string) "percent-encoded api segment normalized"
    "/api/tenants/register"
    (Server_http_guard.path_of_target "/%61pi/tenants/register");
  Alcotest.(check string) "percent-encoded clear segment normalized"
    "/api/auctions/1/clear"
    (Server_http_guard.path_of_target "/api/auctions/1/%63lear");
  Alcotest.(check string) "query string stripped"
    "/api/tenants/register"
    (Server_http_guard.path_of_target "/api/tenants/register?foo=bar");
  Alcotest.(check string) "ipv4 port stripped"
    "127.0.0.1"
    (Server_http_guard.client_ip "127.0.0.1:54321");
  Alcotest.(check string) "bracketed ipv6 port stripped"
    "::1"
    (Server_http_guard.client_ip "[::1]:54321");
  Alcotest.(check string) "bracketed full ipv6 port stripped"
    "2001:db8::1"
    (Server_http_guard.client_ip "[2001:db8::1]:8080");
  Alcotest.(check string) "bare ipv6 preserved"
    "::1"
    (Server_http_guard.client_ip "::1");
  Alcotest.(check string) "bare ipv4 preserved"
    "10.0.0.5"
    (Server_http_guard.client_ip "10.0.0.5");
  Alcotest.(check bool) "prune triggers on new window at cap" true
    (Server_http_guard.should_prune_rate_state ~last_pruned_window:100 ~now:101 ~entry_count:4_096 ~max_entries:4_096);
  Alcotest.(check bool) "prune throttled within same window" false
    (Server_http_guard.should_prune_rate_state ~last_pruned_window:101 ~now:101 ~entry_count:4_096 ~max_entries:4_096);
  Alcotest.(check bool) "prune skipped below cap" false
    (Server_http_guard.should_prune_rate_state ~last_pruned_window:100 ~now:101 ~entry_count:100 ~max_entries:4_096)

let test_bearer_long_jwt_fallthrough () =
  let secret = "jwt-test-secret-must-be-strong-enough" in
  let long_user_id = String.make 120 'u' in
  let token =
    Jwt_session.issue ~secret ~tenant_id:"tenant-1" ~user_id:long_user_id
      ~role:"tenant_admin" ~ttl_seconds:60
  in
  Alcotest.(check bool) "issued JWT exceeds 256-byte api key cap" true
    (String.length token > 256);
  Alcotest.(check bool) "bearer-only API_KEY_INVALID falls through to JWT" true
    (Server_http_guard.should_fallback_to_jwt ~has_x_api_key:false ~has_bearer:true ~invalid_code:"API_KEY_INVALID");
  Alcotest.(check bool) "X-API-Key header rejects immediately" false
    (Server_http_guard.should_fallback_to_jwt ~has_x_api_key:true ~has_bearer:true ~invalid_code:"API_KEY_INVALID");
  Alcotest.(check bool) "other invalid code does not fall through" false
    (Server_http_guard.should_fallback_to_jwt ~has_x_api_key:false ~has_bearer:true ~invalid_code:"OTHER_ERROR");
  Alcotest.(check bool) "long JWT verifies cleanly" true
    (Result.is_ok (Jwt_session.verify ~secret ~token))

let test_ignore_files_hardened () =
  let root = project_root () in
  List.iter
    (fun (filename, extra_patterns) ->
      let content = read_file (Filename.concat root filename) in
      List.iter
        (fun pattern ->
          Alcotest.(check bool) (filename ^ " contains " ^ pattern) true
            (contains ~needle:pattern content))
        ([ ".env*"; "!.env.example"; "**/credentials.json"; "**/*.key"; "**/*.pem" ] @ extra_patterns))
    [ (".gitignore", []); (".dockerignore", [ "**/.env*" ]) ]

let () =
  Alcotest.run "10WH security and hygiene"
    [
      ( "security",
        [
          Alcotest.test_case "webhook rejects empty secret or signature" `Quick
            test_webhook_empty_secret_and_signature;
          Alcotest.test_case "jwt verifies alg, secret, and size" `Quick
            test_jwt_hardening;
          Alcotest.test_case "http client URI and header guards" `Quick
            test_http_client_uri_and_header_guards;
          Alcotest.test_case "clearing model bounds and rejection order" `Quick
            test_clearing_size_bounds_and_order;
          Alcotest.test_case "solver execution timeout bounds" `Quick
            test_solver_execution_timeout_bounds;
          Alcotest.test_case "csv formula injection neutralized" `Quick
            test_csv_formula_injection_neutralized;
          Alcotest.test_case "console page XSS escaping" `Quick
            test_console_page_xss_escaping;
          Alcotest.test_case "import validation row bounds" `Quick
            test_import_validation_bounds;
          Alcotest.test_case "server path canonicalization, client ip, and prune throttle" `Quick
            test_server_http_guard_path_and_rate;
          Alcotest.test_case "bearer long JWT fallthrough" `Quick
            test_bearer_long_jwt_fallthrough;
          Alcotest.test_case "gitignore and dockerignore hardened" `Quick
            test_ignore_files_hardened;
        ] );
    ]
