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

    test "analyzes an absolute lib directory passed directly", %{base: base} do
      project = Path.join(base, "my_project")
      lib = Path.join(project, "lib")
      File.mkdir_p!(lib)

      File.write!(Path.join(lib, "my_mod.ex"), """
      defmodule MyProject.MyMod do
        def run(x), do: x
      end
      """)

      assert [%{name: :run, module: "MyProject.MyMod"}] = Parser.parse_project(lib)
      assert [%{name: :run, module: "MyProject.MyMod"}] = Parser.parse_project(lib <> "/")
    end

    test "analyzes a relative lib directory passed directly" do
      expected =
        "."
        |> Parser.parse_project()
        |> Enum.map(&{&1.module, &1.name, &1.arity})
        |> Enum.sort()

      assert expected != []

      for form <- ["lib", "./lib", "lib/"] do
        actual =
          form
          |> Parser.parse_project()
          |> Enum.map(&{&1.module, &1.name, &1.arity})
          |> Enum.sort()

        assert actual == expected
      end
    end

    test "does not pick up an unrelated sibling directory", %{base: base} do
      # `analyze("stuff/examples/demo")` must not resolve "lib" to the sibling
      # `stuff/examples/lib`.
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

    test "does not match partial directory name suffixes", %{base: base} do
      mylib = Path.join(base, "mylib")
      File.mkdir_p!(mylib)

      File.write!(Path.join(mylib, "m.ex"), """
      defmodule MyLib.M do
        def f(x), do: x
      end
      """)

      assert Parser.parse_project(mylib) == []
    end

    test "resolves multi-segment analyze_paths entries", %{base: base} do
      # `analyze(".../apps/my_app/lib")` with `analyze_paths: ["apps/my_app/lib"]`:
      # the entry must match all segments, not just the basename.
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

    test "returns empty list when a relative multi-segment path does not exist", %{base: base} do
      lib = Path.join([base, "apps", "my_app", "lib"])
      File.mkdir_p!(lib)

      File.write!(Path.join(lib, "m.ex"), """
      defmodule MyApp.M do
        def f(x), do: x
      end
      """)

      assert Parser.parse_project("apps/my_app/lib", analyze_paths: ["apps/my_app/lib"]) == []
    end

    test "does not match parent-traversal entries as direct directory targets", %{base: base} do
      lib = Path.join([base, "project", "lib"])
      File.mkdir_p!(lib)

      File.write!(Path.join(lib, "m.ex"), """
      defmodule M do
        def f(x), do: x
      end
      """)

      # `joined` (`.../project/lib/../../lib`) does not exist, and the fallback
      # must not treat a `..` entry as matching `path` itself.
      assert Parser.parse_project(lib, analyze_paths: ["../../lib"]) == []
    end

    test "analyzes a single file directly without expanding to a sibling lib", %{base: base} do
      app_dir = Path.join(base, "my_app")
      nested_lib = Path.join(app_dir, "lib")
      File.mkdir_p!(nested_lib)

      user_file = Path.join(app_dir, "user.ex")

      File.write!(user_file, """
      defmodule MyApp.User do
        def full_name(a, b), do: a <> " " <> b
      end
      """)

      File.write!(Path.join(nested_lib, "other.ex"), """
      defmodule MyApp.Other do
        def other_fn(x), do: x
      end
      """)

      assert [%{name: :full_name, module: "MyApp.User"}] = Parser.parse_project(user_file)
    end
  end
end
