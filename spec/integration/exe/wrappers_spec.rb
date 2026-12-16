require "spec_helper"
require "fileutils"
require "open3"
require "tmpdir"

RSpec.describe "govuk-docker-up and govuk-docker-run" do
  let(:exe_dir) { File.expand_path("../../../exe", __dir__) }

  around do |example|
    Dir.mktmpdir do |dir|
      @tmp = dir
      # Stands in for `docker`, reporting what `docker compose` would be asked to do.
      @runtime = File.join(dir, "fake-runtime")
      File.write(@runtime, <<~SH)
        #!/usr/bin/env bash
        echo "args: ${*: -2}"
        echo "worktrees: $(env | grep '^GOVUK_WORKTREE_' | sort | paste -sd, -)"
      SH
      FileUtils.chmod("+x", @runtime)
      example.run
    end
  end

  def run_from(app_dir, command, *args)
    dir = File.join(@tmp, app_dir)
    FileUtils.mkdir_p(dir)

    stdout, = Open3.capture3(
      { "GOVUK_DOCKER_CONTAINER_RUNTIME" => @runtime },
      File.join(exe_dir, command), *args,
      chdir: dir, stdin_data: "\n"
    )
    stdout
  end

  # One app name of each shape, as the worktree variable's name is derived from
  # the app's name: a plain one, one with hyphens and one with underscores.
  %w[whitehall publishing-api govuk_publishing_components].each do |app|
    var = "GOVUK_WORKTREE_#{app.upcase.gsub(/[^A-Z0-9]/, '_')}"

    context "in the main checkout of #{app}" do
      it "runs govuk-docker-up against the app's app service" do
        expect(run_from(app, "govuk-docker-up")).to include("args: up #{app}-app")
      end

      it "runs govuk-docker-run against the app's lite service" do
        expect(run_from(app, "govuk-docker-run", "rake")).to include("args: #{app}-lite rake")
      end

      it "does not select a worktree" do
        expect(run_from(app, "govuk-docker-up")).to match(/^worktrees: $/)
      end
    end

    context "in a worktree of #{app} under .claude/worktrees" do
      let(:worktree) { "#{app}/.claude/worktrees/my-branch" }

      it "runs govuk-docker-up against the app's app service" do
        expect(run_from(worktree, "govuk-docker-up")).to include("args: up #{app}-app")
      end

      it "runs govuk-docker-run against the app's lite service" do
        expect(run_from(worktree, "govuk-docker-run", "rake")).to include("args: #{app}-lite rake")
      end

      it "selects the worktree for that app only" do
        expect(run_from(worktree, "govuk-docker-up"))
          .to include("worktrees: #{var}=.claude/worktrees/my-branch\n")
      end

      it "selects the worktree from a subdirectory of it" do
        expect(run_from("#{worktree}/app/models", "govuk-docker-up"))
          .to include("worktrees: #{var}=.claude/worktrees/my-branch\n")
      end
    end
  end
end
