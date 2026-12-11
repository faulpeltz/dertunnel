const js = require("@eslint/js");
const tsPlugin = require("@typescript-eslint/eslint-plugin");
const jestPlugin = require("eslint-plugin-jest");

module.exports = [
    // same scope as the eslintrc setup, which linted `src/` with `--ext .ts` and ignored *.js
    { ignores: ["**/*.js", "**/*.tsx"] },
    js.configs.recommended,
    ...tsPlugin.configs["flat/recommended"],
    jestPlugin.configs["flat/recommended"],
    {
        rules: {
            "prefer-const": ["error", { destructuring: "all" }],
            "@typescript-eslint/no-non-null-assertion": "off",
            "@typescript-eslint/no-unused-vars": "off",
            "@typescript-eslint/no-unused-expressions": "off",
        }
    }
];
