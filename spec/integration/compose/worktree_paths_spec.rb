require "spec_helper"

# Apps can be run from a git worktree (see bin/app_context.sh), so every path
# that points into an app's directory has to follow the worktree when there is
# one, and only for that app: the app's dependencies are other apps, which
# should carry on using their main checkouts.
RSpec.describe "Compose paths within app directories" do
  govuk_root = "${GOVUK_ROOT_DIR:-~/govuk}"

  def self.app_name_in(path)
    path[%r{\A/govuk/([^/$]+)}, 1]
  end

  # Splits "source:mount_point[:options]", ignoring the colons in ${VAR:-default}.
  def self.split_volume(volume)
    masked = volume.gsub(/\$\{[^}]*\}/) { |variable| variable.tr(":", "\0") }
    masked.split(":", 3).map { |part| part&.tr("\0", ":") }
  end

  ComposeHelper.all_services.each do |service_name, service|
    if service["working_dir"]&.start_with?("/govuk/")
      it "configures #{service_name} to start in its app's worktree when there is one" do
        app_name = self.class.app_name_in(service["working_dir"])

        expect(service["working_dir"]).to eq(ComposeHelper.app_dir(app_name))
      end
    end

    service.fetch("volumes", []).each do |volume|
      source, mount_point = split_volume(volume)

      if mount_point.start_with?("/govuk/")
        it "configures #{service_name} to mount #{mount_point} within its app's worktree when there is one" do
          app_name = self.class.app_name_in(mount_point)

          expect(mount_point).to start_with(ComposeHelper.app_dir(app_name))
        end
      end

      # Apps that mount their code somewhere other than /govuk (such as Go
      # apps, which need to be in the GOPATH) select the worktree on the host.
      next unless source.start_with?("#{govuk_root}/")

      it "configures #{service_name} to mount #{source} from its app's worktree when there is one" do
        app_name = source.delete_prefix("#{govuk_root}/")[/\A[^$]+/]

        expect(source).to eq("#{govuk_root}/#{app_name}#{ComposeHelper.worktree_suffix(app_name)}")
      end
    end
  end
end
