defmodule PropWise.Parser do
  @moduledoc """
  Parses Elixir source files and extracts function definitions with their ASTs using Metastatic.
  """

  alias PropWise.{Config, FunctionInfo}

  @doc """
  Parses Elixir files in the given path or file list.
  Returns a list of `PropWise.FunctionInfo` structs.

  Accepts optional `analyze_paths` or `files` options.
  """
  @spec parse_project(String.t(), keyword()) :: [FunctionInfo.t()]
  def parse_project(path, opts \\ []) do
    path
    |> resolve_files(opts)
    |> Enum.flat_map(&parse_file/1)
  end

  @doc """
  Parses a single Elixir file and extracts all function definitions.
  """
  @spec parse_file(String.t()) :: [FunctionInfo.t()]
  def parse_file(file_path) do
    with {:ok, content} <- File.read(file_path),
         {:ok, meta_ast} <- Metastatic.quote(content, :elixir) do
      extract_functions(meta_ast, file_path)
    else
      _ -> []
    end
  end

  defp resolve_files(path, opts) do
    cond do
      files_opt = Keyword.get(opts, :files) ->
        parse_files_list(path, files_opt)

      File.regular?(path) ->
        [path]

      File.dir?(path) ->
        find_elixir_files(path, opts)

      true ->
        []
    end
  end

  defp parse_files_list(base_path, files) when is_list(files) do
    Enum.flat_map(files, &parse_files_list(base_path, &1))
  end

  defp parse_files_list(base_path, files_str) when is_binary(files_str) do
    files_str
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.flat_map(fn file ->
      joined = Path.join(base_path, file)

      target =
        cond do
          File.exists?(joined) -> joined
          File.exists?(file) -> file
          true -> joined
        end

      cond do
        File.regular?(target) -> [target]
        File.dir?(target) -> Path.wildcard(Path.join(target, "**/*.ex"))
        true -> []
      end
    end)
  end

  defp find_elixir_files(path, opts) do
    analyze_paths = Keyword.get(opts, :analyze_paths) || Config.analyze_paths(path)

    effective_paths = maybe_expand_umbrella(path, analyze_paths)

    effective_paths
    |> Enum.flat_map(fn relative_path ->
      # `analyze_paths` entries are relative to the *project root*, while `path`
      # is whatever the user pointed at. Joining unconditionally double-nests
      # them when `path` already is the analysed directory (`Path.join("lib",
      # "lib")` -> `"lib/lib"`), which silently matched zero files and made
      # `PropWise.analyze("lib")` report `total_functions: 0`.
      #
      # Prefer the path that actually exists: the joined one when `path` is a
      # project root, otherwise the bare relative path resolved from `path`'s
      # parent. Fall back to the joined form so the umbrella expansion above
      # (which builds `apps/*/lib` relative to the root) keeps working.
      full_path = resolve_analyze_path(path, relative_path)

      if File.dir?(full_path) do
        Path.join(full_path, "**/*.ex")
        |> Path.wildcard()
      else
        []
      end
    end)
  end

  defp resolve_analyze_path(path, relative_path) do
    joined = Path.join(path, relative_path)

    if File.dir?(joined) do
      joined
    else
      # `path` may already be the analysed directory (`analyze("lib")`), in
      # which case the entry is relative to the project root — the part of
      # `path` before the entry. Accept that form only when `path` *is* the
      # analysed directory (it ends with the `analyze_paths` entry), so the
      # lookup can never pick up an unrelated sibling directory
      # (`analyze("stuff/examples/demo")` must not resolve to
      # `stuff/examples/lib`). Compare the suffix, not the basename, so
      # multi-segment entries (`apps/my_app/lib`) still match.
      #
      # `root` is `nil` unless `path` genuinely has a prefix before the entry.
      # When `path == relative_path` there is no prefix to strip —
      # `String.replace_suffix/3` would leave `path` untouched and make
      # `from_root` self-referential (`apps/my_app/lib/apps/my_app/lib`) — so
      # keep `joined`, which is the pre-existing behaviour for `analyze("lib")`.
      root =
        if String.ends_with?(path, "/" <> relative_path) do
          String.replace_suffix(path, "/" <> relative_path, "")
        end

      from_root =
        case root do
          nil -> joined
          root -> Path.join(root, relative_path)
        end

      if root not in [nil, ".", "./"] and not String.starts_with?(relative_path, "..") and
           File.dir?(from_root) do
        from_root
      else
        joined
      end
    end
  end

  # When analyze_paths is the default ["lib"] and no lib/ exists at the root,
  # but an apps/ directory does, expand to apps/*/lib automatically.
  defp maybe_expand_umbrella(path, ["lib"] = _default_paths) do
    lib_path = Path.join(path, "lib")
    apps_path = Path.join(path, "apps")

    if not File.dir?(lib_path) and File.dir?(apps_path) do
      case File.ls(apps_path) do
        {:ok, entries} ->
          entries
          |> Enum.map(&Path.join("apps", Path.join(&1, "lib")))
          |> Enum.filter(&File.dir?(Path.join(path, &1)))

        {:error, _} ->
          ["lib"]
      end
    else
      ["lib"]
    end
  end

  defp maybe_expand_umbrella(_path, custom_paths), do: custom_paths

  defp extract_functions(meta_ast, file_path) do
    {_ast, {_, functions}} =
      Metastatic.traverse(
        meta_ast,
        {nil, []},
        fn node, {current_mod, acc} -> process_node(node, current_mod, acc, file_path) end,
        fn node, acc -> {node, acc} end
      )

    Enum.reverse(functions)
  end

  defp process_node({:container, meta, _children} = node, _current_mod, acc, _file_path) do
    mod_name = meta[:name] || meta[:module] || "Unknown"
    {node, {mod_name, acc}}
  end

  defp process_node({:function_def, meta, children} = node, current_mod, acc, file_path) do
    info = build_function_info(meta, children, current_mod, file_path)
    {node, {current_mod, [info | acc]}}
  end

  defp process_node(node, current_mod, acc, _file_path) do
    {node, {current_mod, acc}}
  end

  defp build_function_info(meta, children, current_mod, file_path) do
    name_atom = parse_name(meta[:name])
    arity = meta[:arity] || count_params(meta[:params])
    visibility = parse_visibility(meta)
    body = wrap_body(children)

    %FunctionInfo{
      module: current_mod || "Unknown",
      name: name_atom,
      arity: arity,
      args: meta[:params] || [],
      body: body,
      file: file_path,
      line: meta[:line] || 1,
      type: visibility
    }
  end

  # Avoid atom-table exhaustion when analysing untrusted source: only reuse
  # atoms that already exist in the VM, otherwise keep the name as a string.
  defp parse_name(s) when is_binary(s) do
    String.to_existing_atom(s)
  rescue
    ArgumentError -> s
  end

  defp parse_name(a) when is_atom(a), do: a
  defp parse_name(_), do: :unknown

  defp parse_visibility(meta) do
    if meta[:visibility] == :private or meta[:type] == :private do
      :private
    else
      :public
    end
  end

  defp wrap_body([single]), do: single
  defp wrap_body(multiple), do: {:block, [], multiple}

  defp count_params(params) when is_list(params), do: length(params)
  defp count_params(_), do: 0
end
