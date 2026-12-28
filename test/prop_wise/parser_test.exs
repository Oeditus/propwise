defmodule PropWise.ParserTest do
  use ExUnit.Case, async: true

  alias PropWise.Parser

  describe "parse_file/1" do
    test "extracts function definitions from valid Elixir code" do
      test_file = "/tmp/propwise_test_#{System.unique_integer([:positive])}.ex"

      File.write!(test_file, """
      defmodule TestModule do
        def public_function(x, y) do
          x + y
        end

        defp private_function(z) do
          z * 2
        end
      end
      """)

      functions = Parser.parse_file(test_file)

      File.rm!(test_file)

      assert [_, _] = functions
      assert Enum.any?(functions, fn f -> f.name == :public_function and f.arity == 2 end)
      assert Enum.any?(functions, fn f -> f.name == :private_function and f.arity == 1 end)

      # Verify Metastatic MetaAST format
      pub_fn = Enum.find(functions, &(&1.name == :public_function))
      assert match?({:binary_op, meta, _} when is_list(meta), pub_fn.body)
    end

    test "returns empty list for non-existent file" do
      assert [] = Parser.parse_file("/nonexistent/file.ex")
    end
  end

  describe "parse_project/2 umbrella support" do
    setup do
      base = "/tmp/propwise_umbrella_#{System.unique_integer([:positive])}"
      app_lib = Path.join([base, "apps", "my_app", "lib"])
      File.mkdir_p!(app_lib)

      File.write!(Path.join(app_lib, "my_mod.ex"), """
      defmodule MyApp.MyMod do
        def greet(name), do: "Hello, " <> name
      end
      """)

      on_exit(fn -> File.rm_rf!(base) end)
      %{base: base}
    end

    test "auto-detects umbrella project when no lib/ at root", %{base: base} do
      functions = Parser.parse_project(base)
      assert [%{name: :greet, module: "MyApp.MyMod"}] = functions
    end

    test "prefers lib/ when both lib/ and apps/ exist", %{base: base} do
      lib_path = Path.join(base, "lib")
      File.mkdir_p!(lib_path)

      File.write!(Path.join(lib_path, "root_mod.ex"), """
      defmodule RootMod do
        def root_fn(x), do: x
      end
      """)

      functions = Parser.parse_project(base)
      assert [%{name: :root_fn, module: "RootMod"}] = functions
    end

    test "respects explicit analyze_paths over umbrella detection", %{base: base} do
      functions = Parser.parse_project(base, analyze_paths: ["apps/my_app/lib"])
      assert [%{name: :greet}] = functions
    end
  end

  describe "parse_project/2 path resolution" do
    setup do
      base = "/tmp/propwise_resolve_#{System.unique_integer([:positive])}"
      on_exit(fn -> File.rm_rf!(base) end)
      %{base: base}
    end

    test "does not resolve analyze_paths against the process CWD", %{base: base} do
      # A project that has no lib/ of its own — the default ["lib"] entry must
      # not silently fall back to the CWD's lib/ (this repo has one).
      other_project = Path.join(base, "other_project")
      File.mkdir_p!(Path.join(other_project, "src"))

      File.write!(Path.join([other_project, "src", "other.ex"]), """
      defmodule Other do
        def other_fn(x), do: x
      end
      """)

      assert File.dir?("lib")
      assert Parser.parse_project(other_project) == []
    end

    test "resolves analyze_paths relative to path's parent", %{base: base} do
      project = Path.join(base, "my_project")
      lib = Path.join(project, "lib")
      File.mkdir_p!(lib)

      File.write!(Path.join(lib, "my_mod.ex"), """
      defmodule MyProject.MyMod do
        def run(x), do: x
      end
      """)

      # `path` already is the analysed directory, so "lib" is relative to its parent.
      assert [%{name: :run, module: "MyProject.MyMod"}] = Parser.parse_project(lib)
    end

    test "does not resolve the one-level analyze(\"lib\") form against the CWD", %{base: base} do
      # `Path.dirname("lib")` is `"."` — the process CWD — so the parent
      # fallback must not be used for a one-level path. This repo has a lib/,
      # so a CWD escape would return its functions.
      other = Path.join(base, "other_project")
      File.mkdir_p!(Path.join(other, "lib"))

      File.write!(Path.join([other, "lib", "other.ex"]), """
      defmodule Other do
        def other_fn(x), do: x
      end
      """)

      assert File.dir?("lib")
      assert Parser.parse_project("lib") == []
    end

    test "does not pick up an unrelated sibling directory", %{base: base} do
      # `analyze("stuff/examples/demo")` must not resolve "lib" to the sibling
      # `stuff/examples/lib` — the parent fallback only applies when `path` is
      # itself the analysed directory (its basename matches the entry).
      sibling_lib = Path.join([base, "stuff", "examples", "lib"])
      demo = Path.join([base, "stuff", "examples", "demo"])
      File.mkdir_p!(sibling_lib)
      File.mkdir_p!(demo)

      File.write!(Path.join(sibling_lib, "sib.ex"), """
      defmodule Sib do
        def sib_fn(x), do: x
      end
      """)

      assert Parser.parse_project(demo) == []
    end

    test "resolves multi-segment analyze_paths entries", %{base: base} do
      # `analyze("apps/my_app/lib")` with `analyze_paths: ["apps/my_app/lib"]`:
      # the entry must resolve against the project root, not the basename.
      lib = Path.join([base, "apps", "my_app", "lib"])
      File.mkdir_p!(lib)

      File.write!(Path.join(lib, "m.ex"), """
      defmodule MyApp.M do
        def f(x), do: x
      end
      """)

      assert [%{name: :f, module: "MyApp.M"}] =
               Parser.parse_project(lib, analyze_paths: ["apps/my_app/lib"])
    end

    test "does not build a self-referential path when path equals the entry", %{base: base} do
      # `path == relative_path` leaves nothing to strip: `String.replace_suffix/3`
      # would leave `path` untouched and `from_root` would become
      # `apps/my_app/lib/apps/my_app/lib`.
      lib = Path.join([base, "apps", "my_app", "lib"])
      File.mkdir_p!(lib)

      File.write!(Path.join(lib, "m.ex"), """
      defmodule MyApp.M do
        def f(x), do: x
      end
      """)

      # The relative form resolves to nothing (pre-existing behaviour), but it
      # must not silently return a wrong directory.
      assert Parser.parse_project("apps/my_app/lib", analyze_paths: ["apps/my_app/lib"]) == []
    end

    test "does not treat a leading ./ as a project-root prefix", %{base: base} do
      # `analyze("./lib")` is a documented form. Stripping "/lib" from "./lib"
      # leaves "." — the process CWD — so the fallback would resolve to the
      # CWD's lib and return the same functions as analyze(".").
      other = Path.join(base, "other_project")
      File.mkdir_p!(Path.join(other, "lib"))

      File.write!(Path.join([other, "lib", "other.ex"]), """
      defmodule Other do
        def other_fn(x), do: x
      end
      """)

      assert File.dir?("lib")
      assert Parser.parse_project("./lib") == []
    end
  end
end
