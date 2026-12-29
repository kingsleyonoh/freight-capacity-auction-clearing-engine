let path_of_target target =
  let segments = Dream.split_target target |> fst |> Dream.from_path in
  "/" ^ String.concat "/" segments

let all_digits value =
  String.length value > 0
  && String.for_all (function '0' .. '9' -> true | _ -> false) value

let client_ip client =
  let trimmed = String.trim client in
  let length = String.length trimmed in
  if length > 0 && trimmed.[0] = '[' then
    match String.index_opt trimmed ']' with
    | Some close when close > 1 -> String.sub trimmed 1 (close - 1)
    | _ -> trimmed
  else
    match (String.index_opt trimmed ':', String.rindex_opt trimmed ':') with
    | Some first, Some last when first = last ->
        let suffix = String.sub trimmed (first + 1) (length - first - 1) in
        if all_digits suffix then String.sub trimmed 0 first else trimmed
    | _ -> trimmed

let should_prune_rate_state ~last_pruned_window ~now ~entry_count ~max_entries =
  last_pruned_window <> now && entry_count >= max_entries

let should_fallback_to_jwt ~has_x_api_key ~has_bearer ~invalid_code =
  (not has_x_api_key) && has_bearer && invalid_code = "API_KEY_INVALID"
