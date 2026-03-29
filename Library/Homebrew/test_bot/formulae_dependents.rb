# typed: strict
# frozen_string_literal: true

require "json"

module Homebrew
  module TestBot
    class FormulaeDependents < TestFormulae
      DependentFootprint = T.type_alias { T::Set[String] }
      class ParallelDependentTest < T::Struct
        const :pid, Integer
        const :dependent_name, String
        const :lock_set, DependentFootprint
        const :result_reader, IO
        const :ignore_failures, T::Boolean
      end

      MAX_PARALLEL_DEPENDENT_TESTS = 2

      sig { params(testing_formulae: T::Array[String]).returns(T::Array[String]) }
      attr_writer :testing_formulae

      sig { params(tested_formulae: T::Array[String]).returns(T::Array[String]) }
      attr_writer :tested_formulae

      sig {
        params(
          tap:       T.nilable(Tap),
          git:       T.nilable(String),
          dry_run:   T::Boolean,
          fail_fast: T::Boolean,
          verbose:   T::Boolean,
        ).void
      }
      def initialize(tap:, git:, dry_run:, fail_fast:, verbose:)
        super
        @testing_formulae_with_tested_dependents = T.let([], T::Array[String])
        @tested_dependents_list = T.let(nil, T.nilable(Pathname))
        @dependent_testing_formulae = T.let([], T::Array[String])
        @prepared_dependency_formulae = T.let(Set.new, T::Set[String])
      end

      sig { params(args: Homebrew::Cmd::TestBotCmd::Args).void }
      def run!(args:)
        test "brew", "untap", "--force", "homebrew/cask" if !tap&.core_cask_tap? && CoreCaskTap.instance.installed?

        installable_bottles = @tested_formulae - @skipped_or_failed_formulae
        unneeded_formulae = @tested_formulae - @testing_formulae
        @skipped_or_failed_formulae += unneeded_formulae

        info_header "Skipped or failed formulae:"
        puts skipped_or_failed_formulae

        @testing_formulae_with_tested_dependents = []
        @tested_dependents_list = Pathname("tested-dependents-#{Utils::Bottles.tag}.txt")

        @dependent_testing_formulae = sorted_formulae - skipped_or_failed_formulae

        install_formulae_if_needed_from_bottles!(installable_bottles, args:)

        # TODO: move to extend/os
        # rubocop:todo Homebrew/MoveToExtendOS
        artifact_specifier = if OS.linux?
          "{linux,ubuntu}"
        else
          "{macos-#{MacOS.version},#{MacOS.version}-#{Hardware::CPU.arch}}"
        end
        # rubocop:enable Homebrew/MoveToExtendOS

        download_artifacts_from_previous_run!("dependents{,_#{artifact_specifier}*}", dry_run: args.dry_run?)
        @skip_candidates = T.let(
          if (tested_dependents_cache = artifact_cache/@tested_dependents_list).exist?
            tested_dependents_cache.read.split("\n")
          else
            []
          end,
          T.nilable(T::Array[String]),
        )

        @dependent_testing_formulae.each do |formula_name|
          dependent_formulae!(formula_name, args:)
          puts
        end

        return unless GitHub::Actions.env_set?

        # Remove `bash` after it is tested, since leaving a broken `bash`
        # installation in the environment can cause issues with subsequent
        # GitHub Actions steps.
        return unless @dependent_testing_formulae.include?("bash")

        test "brew", "uninstall", "--formula", "--force", "bash"
      end

      private

      sig { params(installable_bottles: T::Array[String], args: Homebrew::Cmd::TestBotCmd::Args).void }
      def install_formulae_if_needed_from_bottles!(installable_bottles, args:)
        installable_bottles.each do |formula_name|
          formula = Formulary.factory(formula_name)
          next if formula.latest_version_installed?

          install_formula_from_bottle!(formula_name, testing_formulae_dependents: true, dry_run: args.dry_run?)
        end
      end

      sig { params(formula_name: String, args: Homebrew::Cmd::TestBotCmd::Args).void }
      def dependent_formulae!(formula_name, args:)
        cleanup_during!(@dependent_testing_formulae, args:)

        test_header(:FormulaeDependents, method: "dependent_formulae!(#{formula_name})")
        @testing_formulae_with_tested_dependents << formula_name

        formula = Formulary.factory(formula_name)

        source_dependents, bottled_dependents, testable_dependents =
          dependents_for_formula(formula, formula_name, args:)

        return if source_dependents.blank? && bottled_dependents.blank? && testable_dependents.blank?

        # If we installed this from a bottle, then the formula isn't linked.
        # If the formula isn't linked, `brew install --only-dependences` does
        # nothing with the message:
        #     Warning: formula x.y.z is already installed, it's just not linked.
        #     To link this version, run:
        #       brew link formula
        unlink_conflicts formula
        test "brew", "link", formula_name unless formula.keg_only?

        # Install formula dependencies. These may not be installed.
        test "brew", "install", "--only-dependencies",
             named_args:      formula_name,
             ignore_failures: !bottled?(formula, no_older_versions: true),
             env:             { "HOMEBREW_DEVELOPER" => nil }
        return unless steps.fetch(-1).passed?

        # Restore etc/var files that may have been nuked in the build stage.
        test "brew", "postinstall",
             named_args:      formula_name,
             ignore_failures: !bottled?(formula, no_older_versions: true)
        return unless steps.fetch(-1).passed?

        # Test texlive first to avoid GitHub-hosted runners running out of storage.
        # TODO: Try generalising this by sorting dependents according to install size,
        #       where ideally install size should include recursive dependencies.
        [source_dependents, bottled_dependents].each do |dependent_array|
          texlive = dependent_array.find { |dependent| dependent.name == "texlive" }
          next unless texlive.present?

          dependent_array.delete(texlive)
          dependent_array.unshift(texlive)
        end

        source_dependents.each do |dependent|
          install_dependent(dependent, testable_dependents, build_from_source: true, args:)
          install_dependent(dependent, testable_dependents, args:) if bottled?(dependent)
        end

        if bottled_dependents.one?
          bottled_dependents.each do |dependent|
            install_dependent(dependent, testable_dependents, args:)
          end
        else
          pipeline_bottled_dependents!(bottled_dependents, testable_dependents, args:)
        end
      end

      sig {
        params(formula: Formula, formula_name: String, args: Homebrew::Cmd::TestBotCmd::Args)
          .returns([T::Array[Formula], T::Array[Formula], T::Array[Formula]])
      }
      def dependents_for_formula(formula, formula_name, args:)
        info_header "Determining dependents..."

        # Always skip recursive dependents on Intel. It's really slow.
        # Also skip recursive dependents on Linux unless it's a Linux-only formula.
        #
        # TODO: move to extend/os
        # rubocop:todo Homebrew/MoveToExtendOS
        skip_recursive_dependents = args.skip_recursive_dependents? ||
                                    (OS.mac? && Hardware::CPU.intel?) ||
                                    (OS.linux? && formula.requirements.exclude?(LinuxRequirement.new))
        # rubocop:enable Homebrew/MoveToExtendOS

        uses_args = %w[--formula --eval-all]
        uses_include_test_args = [*uses_args, "--include-test"]
        uses_include_test_args << "--recursive" unless skip_recursive_dependents
        dependents = with_env(HOMEBREW_STDERR: "1") do
          Utils.safe_popen_read("brew", "uses", *uses_include_test_args, formula_name)
               .split("\n")
        end

        # TODO: Consider handling the following case better.
        #       `foo` has a build dependency on `bar`, and `bar` has a runtime dependency on
        #       `baz`. When testing `baz` with `--build-dependents-from-source`, `foo` is
        #       not tested, but maybe should be.
        dependents += with_env(HOMEBREW_STDERR: "1") do
          Utils.safe_popen_read("brew", "uses", *uses_args, "--include-build", formula_name)
               .split("\n")
        end
        dependents.uniq!
        dependents.sort!

        dependents -= @tested_formulae
        dependents = dependents.map { |d| Formulary.factory(d) }

        dependents = dependents.zip(dependents.map do |f|
          if skip_recursive_dependents
            f.deps.reject(&:implicit?)
          else
            begin
              Dependency.expand(f, cache_key: "test-bot-dependents") do |_, dependency|
                Dependency.skip if dependency.implicit?
                Dependency.keep_but_prune_recursive_deps if dependency.build? || dependency.test?
              end
            rescue TapFormulaUnavailableError => e
              raise if e.tap.installed?

              e.tap.clear_cache
              safe_system "brew", "tap", e.tap.name
              retry
            end
          end.reject(&:optional?)
        end)

        # Defer formulae which could be tested later
        # i.e. formulae that also depend on something else yet to be built in this test run.
        unless args.only_formulae_dependents?
          dependents.reject! do |_, deps|
            still_to_test = @dependent_testing_formulae - @testing_formulae_with_tested_dependents
            deps.map { |d| d.to_formula.full_name }.intersect?(still_to_test)
          end
        end

        # Split into dependents that we could potentially be building from source and those
        # we should not. The criteria is that a dependent must have bottled dependencies, and
        # either the `--build-dependents-from-source` flag was passed or a dependent has no
        # bottle on the current OS.
        source_dependents, dependents = dependents.partition do |dependent, deps|
          # TODO: move to extend/os
          # rubocop:todo Homebrew/MoveToExtendOS
          next false if OS.linux? && dependent.requirements.exclude?(LinuxRequirement.new)
          # rubocop:enable Homebrew/MoveToExtendOS

          all_deps_bottled_or_built = deps.all? do |d|
            bottled_or_built?(d.to_formula, @dependent_testing_formulae)
          end
          args.build_dependents_from_source? && all_deps_bottled_or_built
        end

        # From the non-source list, get rid of any dependents we are only a build dependency to
        dependents.select! do |_, deps|
          deps.reject { |d| d.build? && !d.test? }
              .map(&:to_formula)
              .include?(formula)
        end

        dependents = dependents.transpose.first.to_a
        source_dependents = source_dependents.transpose.first.to_a

        testable_dependents = source_dependents.select(&:test_defined?)
        bottled_dependents = dependents.select { |dep| bottled?(dep) }
        testable_dependents += bottled_dependents.select(&:test_defined?)

        info_header "Source dependents:"
        puts source_dependents

        info_header "Bottled dependents:"
        puts bottled_dependents

        info_header "Testable dependents:"
        puts testable_dependents

        [source_dependents, bottled_dependents, testable_dependents]
      end

      sig {
        params(bottled_dependents: T::Array[Formula],
               testable_dependents: T::Array[Formula], args: Homebrew::Cmd::TestBotCmd::Args).void
      }
      def pipeline_bottled_dependents!(bottled_dependents, testable_dependents, args:)
        info_header "Running bottled dependents:"
        puts bottled_dependents

        dependent_dependency_sets = T.let(
          bottled_dependents.to_h { |dependent| [dependent, dependent_dependencies(dependent, testable_dependents)] },
          T::Hash[Formula, T::Array[Dependency]],
        )

        bottled_dependency_formulae = dependent_dependency_sets.values.flat_map do |dependencies|
          missing_dependency_names(dependencies)
        end.uniq.sort
        if bottled_dependency_formulae.present?
          info_header "Preparing bottled dependent dependencies:"
          puts bottled_dependency_formulae
          install_missing_dependency_formulae(bottled_dependency_formulae, ignore_failures: false)
        end

        lock_sets = T.let(
          bottled_dependents.to_h do |dependent|
            [dependent, dependent_lock_set(dependent, dependent_dependency_sets.fetch(dependent))]
          end,
          T::Hash[Formula, DependentFootprint],
        )
        active_tests = T.let({}, T::Hash[Integer, ParallelDependentTest])
        pending_dependents = T.let(
          bottled_dependents.sort_by do |dependent|
            [testable_dependents.include?(dependent) ? 0 : 1,
             dependent_mutation_set(dependent, dependent_dependency_sets.fetch(dependent)).length]
          end,
          T::Array[Formula],
        )

        until pending_dependents.blank?
          dependent = pending_dependents.find do |candidate|
            mutation_set = dependent_mutation_set(candidate, dependent_dependency_sets.fetch(candidate))
            active_tests.values.none? do |worker|
              worker.lock_set.intersect?(mutation_set)
            end
          end

          unless dependent
            wait_for_parallel_dependent_test(active_tests)
            next
          end

          pending_dependents.delete(dependent)

          worker = install_dependent(
            dependent,
            testable_dependents,
            dependency_closure: dependent_dependency_sets.fetch(dependent),
            lock_set:           lock_sets.fetch(dependent),
            parallel_test:      true,
            args:,
          )
          next if worker.nil?

          puts "Launching parallel test for #{dependent.full_name}"
          active_tests[worker.pid] = worker
          wait_for_parallel_dependent_test(active_tests) while active_tests.length >= MAX_PARALLEL_DEPENDENT_TESTS
        end

        wait_for_parallel_dependent_test(active_tests) until active_tests.blank?
      end

      sig { params(active_tests: T::Hash[Integer, ParallelDependentTest]).void }
      def wait_for_parallel_dependent_test(active_tests)
        pid, = Process.wait2
        worker = active_tests.delete(pid)
        return if worker.nil?

        result_reader = worker.result_reader
        result = T.let(JSON.parse(result_reader.read), T::Hash[String, T.untyped])
        result_reader.close

        status = T.cast(result.fetch("status"), String)
        step = Step.new(
          ["brew", "test", "--retry", "--verbose"],
          named_args:      worker.dependent_name,
          env:             {},
          verbose:         false,
          ignore_failures: worker.ignore_failures,
          repository:,
        )
        step.instance_variable_set(:@status, status.to_sym)
        step.instance_variable_set(:@start_time, Time.at(T.cast(result.fetch("start_time"), Float)))
        step.instance_variable_set(:@end_time, Time.at(T.cast(result.fetch("end_time"), Float)))
        steps << step

        test "brew", "uninstall", "--force", "--ignore-dependencies", worker.dependent_name

        if status == "passed"
          @tested_dependents_list&.write(worker.dependent_name, mode: "a")
          @tested_dependents_list&.write("\n", mode: "a")
        end

        exit 1 if @fail_fast && status == "failed"
      end

      sig {
        params(
          dependent:       Formula,
          env:             T::Hash[String, String],
          ignore_failures: T::Boolean,
          lock_set:        DependentFootprint,
        ).returns(ParallelDependentTest)
      }
      def launch_parallel_dependent_test(dependent, env:, ignore_failures:, lock_set:)
        result_reader, result_writer = IO.pipe
        pid = fork do
          result_reader.close

          # The parent is responsible for stopping the queue; the child must always report back.
          original_fail_fast = @fail_fast
          @fail_fast = false
          test_header(:FormulaeDependents, method: "parallel_test(#{dependent.full_name})")
          test "brew", "test", "--retry", "--verbose",
               named_args:      dependent.full_name,
               env:,
               ignore_failures: ignore_failures
          step = steps.fetch(-1)
          result_writer.write(JSON.generate(
                                status:     step.status.to_s,
                                start_time: T.must(step.start_time).to_f,
                                end_time:   T.must(step.end_time).to_f,
                              ))
        # The child must always report back to the parent, even on unexpected exceptions.
        rescue Exception => e # rubocop:disable Lint/RescueException
          $stderr.puts e.full_message(highlight: false, order: :top)
          result_writer.write(JSON.generate(status: "failed", start_time: Time.now.to_f, end_time: Time.now.to_f))
        ensure
          @fail_fast = T.must(original_fail_fast)
          result_writer.close unless result_writer.closed?
          exit!
        end

        result_writer.close

        ParallelDependentTest.new(
          pid:,
          dependent_name:  dependent.full_name,
          lock_set:,
          result_reader:,
          ignore_failures:,
        )
      end

      sig { params(formula: Formula, dependencies: T::Array[Dependency]).returns(DependentFootprint) }
      def dependent_lock_set(formula, dependencies)
        dependency_formulae = dependencies.map(&:to_formula)
        recursive_formulae = [formula, *dependency_formulae].flat_map do |dep_formula|
          [dep_formula, *recursive_dependency_formulae(dep_formula)]
        end

        Set.new(recursive_formulae.uniq(&:full_name).map(&:full_name))
      end

      sig { params(formula: Formula, dependencies: T::Array[Dependency]).returns(DependentFootprint) }
      def dependent_mutation_set(formula, dependencies)
        dependency_formulae = dependencies.filter_map do |dependency|
          dependency_formula = dependency.to_formula
          next if @prepared_dependency_formulae.include?(dependency_formula.name)
          next if dependency.satisfied? && (dependency_formula.keg_only? || dependency_formula.linked?)

          dependency_formula.full_name
        end

        Set.new([formula.full_name, *dependency_formulae])
      end

      sig {
        params(
          dependent:           Formula,
          testable_dependents: T::Array[Formula],
          args:                Homebrew::Cmd::TestBotCmd::Args,
          build_from_source:   T::Boolean,
          dependency_closure:  T.nilable(T::Array[Dependency]),
          lock_set:            T.nilable(DependentFootprint),
          parallel_test:       T::Boolean,
        ).returns(T.nilable(ParallelDependentTest))
      }
      def install_dependent(dependent, testable_dependents, args:, build_from_source: false, dependency_closure: nil,
                            lock_set: nil,
                            parallel_test: false)
        if @skip_candidates&.include?(dependent.full_name) &&
           artifact_cache_valid?(dependent, formulae_dependents: true)
          @tested_dependents_list&.write(dependent.full_name, mode: "a")
          @tested_dependents_list&.write("\n", mode: "a")
          skipped dependent.name, "#{dependent.full_name} has been tested at #{previous_github_sha}"
          return
        end

        if (messages = unsatisfied_requirements_messages(dependent))
          skipped dependent.name, messages
          return
        end

        if dependent.deprecated? || dependent.disabled?
          verb = dependent.deprecated? ? :deprecated : :disabled
          skipped dependent.name, "#{dependent.full_name} has been #{verb}!"
          return
        end

        cleanup_during!(@dependent_testing_formulae, args:)

        required_dependent_deps = dependent.deps.reject(&:optional?)
        bottled_on_current_version = bottled?(dependent, no_older_versions: true)
        dependent_was_previously_installed = dependent.latest_version_installed?

        dependency_closure ||= dependent_dependencies(dependent, testable_dependents)
        missing_dependencies = missing_dependency_names(dependency_closure)

        unless dependent_was_previously_installed
          build_args = []

          fetch_formulae = missing_dependencies.dup

          if build_from_source
            required_dependent_reqs = dependent.requirements.reject(&:optional?)
            install_curl_if_needed(dependent)
            install_mercurial_if_needed(required_dependent_deps, required_dependent_reqs)
            install_subversion_if_needed(required_dependent_deps, required_dependent_reqs)

            build_args << "--build-from-source"

            test "brew", "fetch", "--build-from-source", "--retry", dependent.full_name
            return if steps.fetch(-1).failed?
          else
            fetch_formulae << dependent.full_name
          end

          if fetch_formulae.present?
            test "brew", "fetch", "--retry", *fetch_formulae
            return if steps.fetch(-1).failed?
          end

          unlink_conflicts dependent

          install_missing_dependency_formulae(
            missing_dependencies,
            build_args:,
            ignore_failures: !bottled_on_current_version,
          )

          env = {}
          env["HOMEBREW_GIT_PATH"] = nil if build_from_source && required_dependent_deps.any? do |d|
            d.name == "git" && (!d.test? || d.build?)
          end
          test "brew", "install", *build_args,
               named_args:      dependent.full_name,
               env:             env.merge({ "HOMEBREW_DEVELOPER" => nil }),
               ignore_failures: !args.test_default_formula? && !bottled_on_current_version
          install_step = steps.fetch(-1)

          return unless install_step.passed?
        end
        return unless dependent.latest_version_installed?

        if !dependent.keg_only? && !dependent.linked_keg.exist?
          unlink_conflicts dependent
          test "brew", "link", dependent.full_name
        end

        # Install the exact missing closure once; for testable dependents this
        # already includes direct test deps and their required recursive deps.
        install_missing_dependency_formulae(
          missing_dependency_names(dependency_closure),
          ignore_failures: !bottled_on_current_version,
        )

        test "brew", "linkage", "--test",
             named_args:      dependent.full_name,
             ignore_failures: !args.test_default_formula? && !bottled_on_current_version
        linkage_step = steps.fetch(-1)

        if linkage_step.passed? && !build_from_source
          # Check for opportunistic linkage. Ignore failures because
          # they can be unavoidable but we still want to know about them.
          test "brew", "linkage", "--cached", "--test", "--strict",
               named_args:      dependent.full_name,
               ignore_failures: !args.test_default_formula?
        end

        if testable_dependents.include? dependent
          dependency_closure.each do |dependency|
            dependency_f = dependency.to_formula
            next if dependency_f.keg_only?
            next if dependency_f.linked?

            unlink_conflicts dependency_f
            test "brew", "link", dependency_f.full_name
          end

          env = {}
          env["HOMEBREW_GIT_PATH"] = nil if required_dependent_deps.any? do |d|
            d.name == "git" && (!d.build? || d.test?)
          end
          if parallel_test
            return launch_parallel_dependent_test(
              dependent,
              env:,
              ignore_failures: !args.test_default_formula? && !bottled_on_current_version,
              lock_set:        T.must(lock_set),
            )
          end

          test "brew", "test", "--retry", "--verbose",
               named_args:      dependent.full_name,
               env:,
               ignore_failures: !args.test_default_formula? && !bottled_on_current_version
          test_step = steps.fetch(-1)
        end

        test "brew", "uninstall", "--force", "--ignore-dependencies", dependent.full_name

        all_tests_passed = (dependent_was_previously_installed || install_step.passed?) &&
                           linkage_step.passed? &&
                           (testable_dependents.exclude?(dependent) || test_step&.passed?)

        if all_tests_passed
          @tested_dependents_list&.write(dependent.full_name, mode: "a")
          @tested_dependents_list&.write("\n", mode: "a")
        end

        return unless GitHub::Actions.env_set?

        if build_from_source &&
           !bottled_on_current_version &&
           !dependent_was_previously_installed &&
           all_tests_passed &&
           dependent.deps.all? { |d| bottled?(d.to_formula, no_older_versions: true) }
          # TODO: move to extend/os
          # rubocop:todo Homebrew/MoveToExtendOS
          os_string = if OS.mac?
            str = "macOS #{MacOS.version.pretty_name} (#{MacOS.version})"
            str << " on Apple Silicon" if Hardware::CPU.arm?

            str
          else
            OS.kernel_name
          end
          # rubocop:enable Homebrew/MoveToExtendOS

          puts GitHub::Actions::Annotation.new(
            :notice,
            "All tests passed.",
            file:  dependent.path.to_s.delete_prefix("#{repository}/"),
            title: "#{dependent} should be bottled for #{os_string}!",
          )
        end

        nil
      end

      sig { params(dependencies: T::Array[Dependency]).returns(T::Array[String]) }
      def missing_dependency_names(dependencies)
        dependencies.reject(&:satisfied?).map(&:name).reject do |formula_name|
          @prepared_dependency_formulae.include?(formula_name)
        end.uniq.sort
      end

      sig {
        params(
          formula_names:   T::Array[String],
          ignore_failures: T::Boolean,
          build_args:      T::Array[String],
        ).void
      }
      def install_missing_dependency_formulae(formula_names, ignore_failures:, build_args: [])
        return if formula_names.blank?

        test "brew", "install", *build_args, "--formula", *formula_names,
             ignore_failures:,
             env:             { "HOMEBREW_DEVELOPER" => nil }
        @prepared_dependency_formulae.merge(formula_names) if steps.fetch(-1).passed?
      end

      sig { params(dependent: Formula, testable_dependents: T::Array[Formula]).returns(T::Array[Dependency]) }
      def dependent_dependencies(dependent, testable_dependents)
        Dependency.expand(
          dependent,
          cache_key: "test-bot-dependent-dependencies-#{dependent.full_name}",
        ) do |dep_dependent, dependency|
          next if !dependency.build? && !dependency.test? && !dependency.optional?
          next if dependency.test? &&
                  dep_dependent == dependent &&
                  !dependency.optional? &&
                  testable_dependents.include?(dependent)

          Dependency.prune
        end
      end

      sig { params(formula: Formula).returns(T::Array[Formula]) }
      def recursive_dependency_formulae(formula)
        formula.recursive_dependencies.reject(&:optional?).map(&:to_formula)
      rescue TapFormulaUnavailableError => e
        raise if e.tap.installed?

        e.tap.clear_cache
        safe_system "brew", "tap", e.tap.name
        retry
      end

      sig { params(formula: Formula).void }
      def unlink_conflicts(formula)
        return if formula.keg_only?
        return if formula.linked_keg.exist?

        conflicts = formula.conflicts.map { |c| Formulary.factory(c.name) }.select(&:any_version_installed?)
        formula_recursive_dependencies = begin
          formula.recursive_dependencies
        rescue TapFormulaUnavailableError => e
          raise if e.tap.installed?

          e.tap.clear_cache
          safe_system "brew", "tap", e.tap.name
          retry
        end
        formula_recursive_dependencies.each do |dependency|
          conflicts += dependency.to_formula.conflicts.map do |c|
            Formulary.factory(c.name)
          end.select(&:any_version_installed?)
        end
        conflicts.each do |conflict|
          test "brew", "unlink", conflict.name
        end
      end
    end
  end
end
