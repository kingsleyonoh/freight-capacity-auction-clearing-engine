open Lwt.Infix

type result = { terminal_status : string; stdout : string; stderr : string; input_hash : string; output_hash : string }

let max_input_bytes = 16 * 1024 * 1024
let max_timeout_seconds = 3_600.

let read_file_bounded path =
  try
    let channel = open_in_bin path in
    Fun.protect
      ~finally:(fun () -> close_in_noerr channel)
      (fun () ->
        let length = in_channel_length channel in
        if length < 0 || length > max_input_bytes then Error "SOLVER_INPUT_TOO_LARGE"
        else Ok (really_input_string channel length))
  with Sys_error _ -> Ok ""

let run runner ~executable ~model_path ~data_path ~timeout =
  if (not (Float.is_finite timeout)) || timeout <= 0. || timeout > max_timeout_seconds then
    Lwt.return (Error "SOLVER_TIMEOUT_INVALID")
  else
    match (read_file_bounded model_path, read_file_bounded data_path) with
    | Error error, _ | _, Error error -> Lwt.return (Error error)
    | Ok model_content, Ok data_content ->
        if String.length model_content + String.length data_content > max_input_bytes then
          Lwt.return (Error "SOLVER_INPUT_TOO_LARGE")
        else
          let input = model_content ^ "\n" ^ data_content in
          let time_limit_ms = max 1 (int_of_float (Float.ceil (timeout *. 1_000.))) in
          let argv = [ "--time-limit"; string_of_int time_limit_ms; model_path; data_path ] in
          let request = Process_runner.request ~executable ~argv ~env:[] ~stdin:"" ~stdin_limit:0 ~stdout_limit:1_048_576 ~stderr_limit:65_536 ~timeout ~term_grace:0.2 () in
          Process_runner.run runner request >|= function
          | Error error -> Error (Process_runner.error_code error)
          | Ok output ->
              (match Solver_backend.parse_minizinc_stream output.stdout with
               | Error _ -> Error "SOLVER_OUTPUT_INVALID"
               | Ok status -> Ok { terminal_status = Solver_backend.terminal_status_name status; stdout = output.stdout; stderr = output.stderr; input_hash = Digestif.SHA256.digest_string input |> Digestif.SHA256.to_hex; output_hash = Digestif.SHA256.digest_string output.stdout |> Digestif.SHA256.to_hex })
