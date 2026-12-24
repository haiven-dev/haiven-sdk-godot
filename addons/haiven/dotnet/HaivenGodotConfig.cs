using Godot;
using Haiven.Sdk;
using Haiven.Sdk.Json;

namespace Haiven.Sdk.Godot
{
    /// <summary>
    /// Loads the configuration file Studio's config download gives a Godot game:
    /// <c>res://haiven.cfg</c>, whose <c>[haiven]</c> section holds
    /// <c>environment</c>, <c>integration_id</c>, <c>redirect_uri</c>,
    /// <c>app_id</c> and <c>api_base_url</c>. <c>environment_id</c> is the same
    /// value as <c>integration_id</c>. Either key supplies it, and both must
    /// match when set. <c>integration_id</c> is not removed.
    /// </summary>
    public static class HaivenGodotConfig
    {
        /// <summary>Where the config download goes in a Godot project.</summary>
        public const string DefaultPath = "res://haiven.cfg";

        /// <summary>The section the keys live in.</summary>
        public const string Section = "haiven";

        /// <summary>Reads and validates the configuration file.</summary>
        /// <exception cref="System.IO.FileNotFoundException">The file is missing or cannot be parsed.</exception>
        /// <exception cref="HaivenJsonException"><c>environment_id</c> and <c>integration_id</c> are both set and differ.</exception>
        /// <exception cref="HaivenSdkException">The configuration is refused; see its <c>Code</c>.</exception>
        public static HaivenConfig Load(string path = DefaultPath)
        {
            var file = new ConfigFile();
            var loaded = file.Load(path);
            if (loaded != Error.Ok)
            {
                throw new System.IO.FileNotFoundException(
                    "No Haiven config at " + path + " (" + loaded + "); download it from Studio > SDK.", path);
            }
            string? Key(string name) =>
                file.HasSectionKey(Section, name) ? file.GetValue(Section, name).AsString() : null;
            var integrationId = Key("integration_id");
            var environmentId = Key("environment_id");
            if (integrationId != null && environmentId != null && integrationId != environmentId)
            {
                throw new HaivenJsonException("haiven.cfg: environment_id and integration_id must match.");
            }
            return new HaivenConfig(
                integrationId ?? environmentId,
                Key("environment"),
                Key("redirect_uri"),
                Key("app_id"),
                Key("api_base_url"));
        }
    }
}
