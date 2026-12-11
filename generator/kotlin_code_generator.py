"""
Kotlin code generator - generates Kotlin code from AT Protocol lexicons.
"""
import json
from typing import Dict, List, Any, Optional
from base_code_generator import BaseCodeGenerator
from kotlin_type_converter import KotlinTypeConverter, convert_to_pascal_case
from kotlin_enum_generator import KotlinEnumGenerator
from kotlin_templates import KotlinTemplateManager


def record_value_refs(registry):
    """Named definitions reachable from repository records, including array and union members."""
    pending = [key for key, schema in registry.items() if schema.get('type') == 'record']
    visited = set()

    def references(schema):
        kind = schema.get('type')
        if kind == 'record':
            yield from references(schema['record'])
        elif kind == 'object':
            for prop in schema.get('properties', {}).values():
                yield from references(prop)
        elif kind == 'array':
            yield from references(schema['items'])
        elif kind == 'ref':
            yield schema['ref']
        elif kind == 'union':
            yield from schema.get('refs', [])

    while pending:
        key = pending.pop()
        if key in visited or key not in registry:
            continue
        visited.add(key)
        nsid = key.split('#')[0]
        for ref in references(registry[key]):
            target = nsid + ref if ref.startswith('#') else ref
            pending.append(target.removesuffix('#main'))
    return visited


class KotlinCodeGenerator(BaseCodeGenerator):
    """Generates Kotlin code from lexicons."""

    def __init__(self, lexicon: Dict[str, Any], cycle_detector=None, overlay=False):
        self.overlay = overlay
        super().__init__(lexicon, cycle_detector)

        self.class_name = convert_to_pascal_case(self.lexicon_id)
        self.object_name = self.class_name + "Defs"
        registry = getattr(cycle_detector, 'schemas_by_ref', None) or {
            self.lexicon_id if name == 'main' else f"{self.lexicon_id}#{name}": schema
            for name, schema in self.defs.items()
        }
        self.record_values = record_value_refs(registry)
        self.sealed_interfaces = ""
        self.enum_classes = ""
        self.strict_ref_serializers = {}

        self.template_manager = KotlinTemplateManager()
        self.type_converter = KotlinTypeConverter(self)
        self.enum_generator = KotlinEnumGenerator(self)

    def get_file_extension(self) -> str:
        """Return .kt for Kotlin files."""
        return '.kt'

    def convert(self) -> str:
        """Generate Kotlin code for the lexicon."""
        try:
            main_def_type = self.main_def.get('type', '')

            # Initialize components
            query_code = ""
            procedure_code = ""
            subscription_code = ""
            parameters_code = ""
            input_code = ""
            output_code = ""
            message_code = ""
            errors_code = ""
            record_code = ""
            lex_definitions_code = ""
            main_properties_code = ""
            space_declaration_code = ""

            # Generate based on lexicon type
            if not self.main_def:
                # Definitions-only file
                lex_definitions_code = self.generate_lex_definitions()
            elif main_def_type == 'integer':
                lex_definitions_code = self.generate_lex_definitions()
                main_properties_code = f"typealias {self.class_name} = {self.type_converter._integer_type(self.main_def)}"
            elif main_def_type == 'object':
                lex_definitions_code = self.generate_lex_definitions()
                main_properties_code = self.generate_main_properties()
            elif main_def_type == 'record':
                record_code = self.generate_record()
                lex_definitions_code = self.generate_lex_definitions()
            elif main_def_type == 'space':
                space_declaration_code = self.generate_space_declaration()
            elif main_def_type == 'query':
                parameters_code = self.generate_parameters(self.main_def.get('parameters'))
                output_code = self.generate_output(self.main_def.get('output'))
                errors_code = self.generate_errors(self.main_def.get('errors'))
                lex_definitions_code = self.generate_lex_definitions()
                query_code = self.generate_query_function()
            elif main_def_type == 'procedure':
                parameters_code = self.generate_parameters(self.main_def.get('parameters'))
                input_code = self.generate_input(self.main_def.get('input'))
                output_code = self.generate_output(self.main_def.get('output'))
                errors_code = self.generate_errors(self.main_def.get('errors'))
                lex_definitions_code = self.generate_lex_definitions()
                procedure_code = self.generate_procedure_function()
            elif main_def_type == 'subscription':
                parameters_code = self.generate_parameters(self.main_def.get('parameters'))
                message_code = self.generate_message(self.main_def.get('message'))
                errors_code = self.generate_errors(self.main_def.get('errors'))
                lex_definitions_code = self.generate_lex_definitions()
                subscription_code = self.generate_subscription_function()

            # Process all union types
            self.generate_all_unions()

            # Render main template
            kotlin_code = self.template_manager.main_template.render(
                lexicon_id=self.lexicon_id,
                lexicon_version=self.lexicon_version,
                description=self.description,
                class_name=self.class_name,
                object_name=self.object_name,
                sealed_interfaces=self.sealed_interfaces,
                enum_classes=self.enum_classes,
                strict_ref_serializers="\n\n".join(self.strict_ref_serializers.values()),
                lex_definitions=lex_definitions_code,
                record=record_code,
                main_properties=main_properties_code,
                parameters=parameters_code,
                input=input_code,
                output=output_code,
                message=message_code,
                errors=errors_code,
                query=query_code,
                procedure=procedure_code,
                subscription=subscription_code,
                space_declaration=space_declaration_code,
            )

            return self.post_process_kotlin_code(kotlin_code)
        except Exception:
            raise

    def generate_space_declaration(self) -> str:
        key_type = self.main_def.get('key', 'tid')
        title = json.dumps(self.main_def['title']) if isinstance(self.main_def.get('title'), str) else 'null'
        title_lang = self.main_def.get('title:lang', {})
        if not isinstance(title_lang, dict):
            title_lang = {}
        title_lang_literal = ', '.join(
            f'{json.dumps(language)} to {json.dumps(value)}'
            for language, value in sorted(title_lang.items())
            if isinstance(language, str) and isinstance(value, str)
        )
        collections = self.main_def.get('collections', [])
        collections_literal = ', '.join(json.dumps(value) for value in collections)
        return f'''    data class SpaceDeclarationDescriptor(
        val nsid: String,
        val keyType: String,
        val title: String?,
        val titleLang: Map<String, String>,
        val collections: List<String>,
    )

    val spaceDeclaration = SpaceDeclarationDescriptor(
        nsid = "{self.lexicon_id}", keyType = {json.dumps(key_type)},
        title = {title}, titleLang = mapOf({title_lang_literal}),
        collections = listOf({collections_literal}),
    )'''

    def generate_properties(
        self,
        properties: Dict[str, Any],
        required_fields: List[str],
        current_struct_name: str,
        context_identity=None,
        nullable_fields=None,
        preserve_optional_nulls=False,
    ) -> List[Dict[str, Any]]:
        """Generate property definitions."""
        nullable_fields = nullable_fields or []
        kotlin_properties = []

        for name, prop in properties.items():
            if prop.get('x-security-strict-decode') and prop.get('type') != 'ref':
                raise ValueError(
                    f"x-security-strict-decode is supported only on ref properties: '{name}'"
                )
            kotlin_type = self.type_converter.determine_type(
                name, prop, required_fields, current_struct_name,
                context_identity=context_identity,
                nullable_fields=nullable_fields,
            )
            description = prop.get('description', '')
            is_optional = name not in required_fields
            is_nullable = name in nullable_fields

            strict_decode = bool(prop.get('x-security-strict-decode'))
            strict_serializer = None
            if strict_decode:
                allowed_keys, expected_type_identifier = self.resolve_strict_ref_contract(
                    prop['ref']
                )
                strict_serializer = (
                    current_struct_name
                    + convert_to_pascal_case(name)
                    + "StrictReferenceSerializer"
                )
                serializer_source = self.template_manager.strict_ref_serializer_template.render(
                    serializer_name=strict_serializer,
                    target_type=kotlin_type.rstrip('?'),
                    nullable=(is_optional or is_nullable) and not (preserve_optional_nulls and is_optional and is_nullable),
                    allowed_keys_literal=", ".join(
                        json.dumps(key) for key in allowed_keys
                    ),
                    expected_type_identifier_literal=json.dumps(
                        expected_type_identifier
                    ),
                )
                existing_source = self.strict_ref_serializers.get(strict_serializer)
                if existing_source is not None and existing_source != serializer_source:
                    raise ValueError(
                        f"strict reference serializer collision for '{strict_serializer}'"
                    )
                self.strict_ref_serializers[strict_serializer] = serializer_source

            kotlin_properties.append({
                'name': name,
                'type': kotlin_type,
                'optional': is_optional,
                'nullable': is_nullable,
                'description': description,
                'strict_decode': strict_decode,
                'strict_serializer': strict_serializer,
            })

        return kotlin_properties

    def resolve_strict_ref_contract(self, ref: str) -> tuple[List[str], str]:
        nsid, separator, fragment = ref.partition('#')
        if not nsid or nsid == self.lexicon_id:
            target_name = fragment if separator else 'main'
            schema = self.defs.get(target_name)
            qualified_ref = (
                self.lexicon_id
                if target_name == 'main'
                else f"{self.lexicon_id}#{target_name}"
            )
        else:
            qualified_ref = nsid if not separator or fragment == 'main' else ref
            registry = getattr(self.cycle_detector, 'schemas_by_ref', None)
            schema = registry.get(qualified_ref) if registry is not None else None

        if not isinstance(schema, dict):
            raise ValueError(
                f"strict reference '{ref}' cannot be resolved to a canonical schema"
            )

        schema_type = schema.get('type')
        if schema_type == 'record':
            object_schema = schema.get('record')
        elif schema_type == 'object':
            object_schema = schema
        else:
            raise ValueError(
                f"strict reference '{qualified_ref}' must target an object or record schema"
            )

        properties = (
            object_schema.get('properties')
            if isinstance(object_schema, dict)
            else None
        )
        if not isinstance(properties, dict):
            raise ValueError(
                f"strict reference '{qualified_ref}' has no canonical object properties"
            )
        return sorted(properties.keys()), qualified_ref

    def generate_main_properties(self) -> str:
        """Generate properties for main object type."""
        properties = self.main_def.get('properties', {})
        required = self.main_def.get('required', [])
        nullable = self.main_def.get('nullable', [])

        props = self.generate_properties(
            properties, required, self.class_name, nullable_fields=nullable
        )

        if self.lexicon_id in self.record_values:
            return self.record_value(self.class_name, props)
        return self.template_manager.properties_template.render(
            properties=props,
            class_name=self.class_name
        )

    def generate_lex_definitions(self) -> str:
        """Generate nested type definitions."""
        definitions = []
        strict_documentation_defs = set()
        output = self.main_def.get('output')
        if isinstance(output, dict):
            schema = output.get('schema')
            if isinstance(schema, dict):
                properties = schema.get('properties')
                if isinstance(properties, dict):
                    for prop in properties.values():
                        if not isinstance(prop, dict) or not prop.get('x-security-strict-decode'):
                            continue
                        ref = prop.get('ref')
                        if isinstance(ref, str) and ref.startswith('#'):
                            strict_documentation_defs.add(ref[1:])

        for name, def_schema in self.defs.items():
            if name == 'main':
                continue

            def_type = def_schema.get('type', '')
            class_name = self.class_name + convert_to_pascal_case(name)
            print(f"Processing def: {name}, type: {def_type}")

            if def_type == 'object':
                properties = self.generate_properties(
                    def_schema.get('properties', {}),
                    def_schema.get('required', []),
                    class_name,
                    context_identity=("definition", name),
                    nullable_fields=def_schema.get('nullable', []),
                )
                ref = f"{self.lexicon_id}#{name}"
                if ref in self.record_values:
                    definitions.append({
                        'type': 'record_value',
                        'code': self.record_value(class_name, properties, def_schema.get('description', ''), ref),
                    })
                    continue
                definitions.append({
                    'name': class_name,
                    'type': 'data_class',
                    'type_identifier': f"{self.lexicon_id}#{name}",
                    'properties': properties,
                    'description': def_schema.get('description', ''),
                    'security_strict_documentation': name in strict_documentation_defs,
                })

            elif def_type == 'string' and 'enum' in def_schema:
                enum_name = self.class_name + "Defs" + convert_to_pascal_case(name)
                identity = ("definition", self.lexicon_id, name)
                self.enum_generator.generate_closed_string_enum(enum_name, def_schema['enum'], identity)
            elif def_type == 'string' and 'knownValues' in def_schema:
                print(f"Generating enum for {name}")
                # Generate enum class
                known_values = def_schema['knownValues']
                self.enum_generator.generate_enum_class_from_known_values(class_name, known_values)

            elif def_type == 'union':
                # Named top-level union def (e.g. defs#signedTransition).
                # convert_ref resolves refs to these as the bare {Class}{Def}
                # name, so the sealed interface must carry exactly that name
                # rather than the property-union {Struct}{Prop}Union form.
                raw_refs = def_schema.get('refs', [])
                converted_refs = [self.type_converter.convert_ref(r) for r in raw_refs]
                self.enum_generator.generate_sealed_interface_for_union_def(
                    class_name, converted_refs, raw_refs=raw_refs, definition_ref=f"{self.lexicon_id}#{name}"
                )

            elif def_type in ('string', 'bytes', 'integer'):
                # Plain named scalar def — no enum, no knownValues, so the
                # branches above didn't claim it. convert_ref still resolves
                # refs to it as {Class}{Def}, so alias that name to the
                # underlying primitive.
                definitions.append({
                    'name': class_name,
                    'type': 'type_alias',
                    'target': self.type_converter._get_base_type(def_schema, name, class_name),
                    'description': def_schema.get('description', ''),
                })

            elif def_type == 'array':
                # Generate type alias for array
                item_type = self.type_converter._get_array_item_type(def_schema, name, class_name)
                definitions.append({
                    'name': class_name,
                    'type': 'type_alias',
                    'target': f"List<{item_type}>",
                    'description': def_schema.get('description', '')
                })
                
                # Also handle union items if present
                if def_schema.get('items', {}).get('type') == 'union':
                    raw_refs = def_schema['items'].get('refs', [])
                    converted_refs = [self.type_converter.convert_ref(r) for r in raw_refs]
                    self.enum_generator.generate_sealed_interface_for_union_array(self.class_name, name, converted_refs, raw_refs=raw_refs)

            elif def_type == 'token':
                # Tokens are bare wire constants referenced by value inside
                # enum/knownValues lists, never by `ref`, so they need no
                # Kotlin declaration. Verified across both corpora: zero refs
                # resolve to a token def.
                pass

            else:
                # Every shape above either declares a type or is deliberately
                # skipped. Falling through silently is what let union, bytes,
                # and plain-string defs mint 19 undeclared names that convert_ref
                # was already handing out — so an unknown shape is a generator
                # bug, not something to emit nothing for.
                raise ValueError(
                    f"unhandled lexicon def shape '{def_type}' for "
                    f"'{self.lexicon_id}#{name}': convert_ref would resolve refs "
                    f"to it as '{class_name}' with no declaration to match"
                )

        return self.template_manager.lex_definitions_template.render(
            definitions=definitions
        )

    def generate_record(self) -> str:
        """Generate a record type (data class)."""
        if 'record' not in self.main_def:
            return ""

        record_schema = self.main_def['record']
        properties = self.generate_properties(
            record_schema.get('properties', {}),
            record_schema.get('required', []),
            self.class_name,
            nullable_fields=record_schema.get('nullable', []),
        )

        return self.record_value(self.class_name, properties, self.description, self.lexicon_id, tagged=True)

    def record_value(self, class_name, properties, description='', type_identifier=None, tagged=False):
        extras = 'extraFields'
        while any(prop['name'] == extras for prop in properties):
            extras += '_'
        return self.template_manager.record_template.render(
            class_name=class_name, properties=properties, description=description,
            extra_fields=extras, type_identifier=type_identifier, tagged=tagged,
        )

    def is_cursor_paginated(self) -> bool:
        """Match queries with an optional, opaque string cursor on both sides."""
        output = self.main_def.get('output', {})
        schema = output.get('schema', {})
        if (self.main_def.get('type') != 'query'
                or output.get('encoding', 'application/json') != 'application/json'
                or schema.get('type') != 'object'):
            return False
        for obj in (self.main_def.get('parameters', {}), schema):
            cursor = obj.get('properties', {}).get('cursor', {})
            if (cursor.get('type') != 'string' or 'cursor' in obj.get('required', [])
                    or any(key in cursor for key in ('format', 'enum', 'knownValues'))):
                return False
        return 'cursor' not in schema.get('nullable', [])

    def generate_parameters(self, parameters: Optional[Dict[str, Any]]) -> str:
        """Generate query parameters data class."""
        if not parameters:
            return ""

        properties = self.generate_properties(
            parameters.get('properties', {}),
            parameters.get('required', []),
            self.class_name + "Parameters",
            nullable_fields=parameters.get('nullable', []),
        )

        return self.template_manager.parameters_template.render(
            paginated=self.is_cursor_paginated(),
            properties=properties,
            class_name=self.class_name
        )

    def generate_input(self, input_obj: Optional[Dict[str, Any]]) -> str:
        """Generate input data class for procedures."""
        if not input_obj:
            return ""

        encoding = input_obj.get('encoding', '')

        # Handle binary data inputs
        if 'schema' not in input_obj:
            if encoding and encoding != 'application/json':
                properties = [{'name': 'data', 'type': 'ByteArray', 'optional': False, 'description': ''}]
                return self.template_manager.input_template.render(properties=properties, class_name=self.class_name)
            return ""

        input_schema = input_obj['schema']

        # Handle ref type
        if input_schema.get('type') == 'ref':
            ref_type = self.type_converter.convert_ref(input_schema['ref'])
            properties = [{'name': 'data', 'type': ref_type, 'optional': False, 'description': ''}]
        # Handle binary encoding
        elif encoding and encoding not in ['', 'application/json']:
            properties = [{'name': 'data', 'type': 'ByteArray', 'optional': False, 'description': ''}]
        else:
            properties = self.generate_properties(
                input_schema.get('properties', {}),
                input_schema.get('required', []),
                self.class_name + "Input",
                nullable_fields=input_schema.get('nullable', []),
                preserve_optional_nulls=True,
            )

        # Keep nullable and omitted procedure arguments distinct on the wire.
        nullable_optional = set(input_schema.get('nullable', ())) - set(input_schema.get('required', ()))
        if nullable_optional:
            used = {prop['name'] for prop in properties}
            presence = [prop for prop in properties if prop['name'] in nullable_optional]
            for prop in presence:
                flag = prop['name'] + 'IsExplicitNull'
                while flag in used:
                    flag += '_'
                used.add(flag)
                prop['flag'] = flag
            return self.template_manager.env.get_template('optionalNullableInput.jinja').render(
                class_name=self.class_name, properties=properties, presence=presence,
            )
        return self.template_manager.input_template.render(
            properties=properties,
            class_name=self.class_name
        )

    @staticmethod
    def _is_binary_output(output_obj: Optional[Dict[str, Any]]) -> bool:
        """True when the output is a raw (non-JSON) body.

        Such outputs are emitted as a one-field wrapper holding `data: ByteArray`,
        and the endpoint function must fetch the body as raw bytes and wrap it:
        the wrapper class is not JSON-decodable from a binary body. Keep the
        output builder and the query/procedure functions on this one predicate.
        """
        if not output_obj:
            return False
        encoding = output_obj.get('encoding', '')
        output_schema = output_obj.get('schema', {})
        if output_schema.get('type') == 'ref':
            return False
        return encoding == '*/*' or bool(
            encoding and encoding != 'application/json' and not output_schema.get('properties')
        )

    def generate_output(self, output_obj: Optional[Dict[str, Any]]) -> str:
        """Generate output data class."""
        if not output_obj:
            return ""

        encoding = output_obj.get('encoding', '')
        output_schema = output_obj.get('schema', {})

        # Handle type alias
        if output_schema.get('type') == 'ref':
            ref_type = self.type_converter.convert_ref(output_schema['ref'])
            return self.template_manager.output_template.render(
                is_type_alias=True,
                type_alias_target=ref_type,
                properties=[],
                class_name=self.class_name
            )

        # Handle binary output
        if self._is_binary_output(output_obj):
            properties = [{'name': 'data', 'type': 'ByteArray', 'optional': False, 'description': ''}]
        elif output_schema.get('properties'):
            properties = self.generate_properties(
                output_schema.get('properties', {}),
                output_schema.get('required', []),
                self.class_name + "Output",
                nullable_fields=output_schema.get('nullable', []),
            )
        else:
            properties = []

        return self.template_manager.output_template.render(
            paginated=self.is_cursor_paginated(),
            is_type_alias=False,
            type_alias_target=None,
            properties=properties,
            class_name=self.class_name
        )

    def generate_message(self, message_obj: Optional[Dict[str, Any]]) -> str:
        """Generate message data class (or register a union sealed interface) for subscriptions."""
        if not message_obj:
            return ""

        schema = message_obj.get('schema', {})
        schema_type = schema.get('type', '')

        if schema_type == 'ref':
            # Message schema delegating to a named def (a union def in the
            # corpus's defs lexicon). Callers reference <Class>Message, so
            # alias it to the target instead of emitting an empty class that
            # would shadow the real variants.
            target = self.type_converter.convert_ref(schema['ref'])
            return f"typealias {self.class_name}Message = {target}\n"

        if schema_type == 'union':
            # For union messages the "type" is a sealed interface that the enum
            # generator emits into self.sealed_interfaces. We still render an
            # (empty) Message placeholder so the main template's {% if message %}
            # block keeps emitting something familiar, but the real flow element
            # type is the union — tracked via self.subscription_message_union.
            #
            # Filter out refs that resolve to non-object lexicon defs (e.g.
            # `type: "bytes"` targets like `place.stream.live.subscribeSegments`'s
            # `#segment`). The codegen doesn't emit data classes for those, so
            # including them as sealed-interface variants produces an
            # unresolved-type compile error. They're surfaced via the synthetic
            # `Unexpected` variant at runtime until the generator grows
            # primitive-ref support (see subscription.jinja).
            raw_refs = schema.get('refs', [])
            filtered_raw_refs = [
                r for r in raw_refs
                if self._resolve_ref_def_type(r) in ('object', None)
            ]
            refs = [self.type_converter.convert_ref(r) for r in filtered_raw_refs]
            self.enum_generator.generate_sealed_interface_for_union(
                self.class_name, "Message", refs, raw_refs=filtered_raw_refs
            )
            # Empty Message class is still rendered so existing callers that
            # reference <Class>Message by name don't break. The real element
            # type is <Class>MessageUnion.
            return self.template_manager.message_template.render(
                properties=[],
                class_name=self.class_name
            )

        properties = self.generate_properties(
            schema.get('properties', {}),
            schema.get('required', []),
            self.class_name + "Message",
            nullable_fields=schema.get('nullable', []),
        )

        return self.template_manager.message_template.render(
            properties=properties,
            class_name=self.class_name
        )

    def generate_errors(self, errors: Optional[List[Dict[str, str]]]) -> str:
        """Generate error sealed class."""
        if not errors:
            return ""

        return self.template_manager.errors_enum_template.render(
            errors=errors,
            class_name=self.class_name
        )


    def _receiver_type(self, namespace_parts):
        """Extension receiver for endpoint functions.

        Core: nested inner classes on the client (ATProtoClient.Chat.Bsky.Convo).
        Overlay: standalone namespace classes generated alongside this package
        (ComExampleChatNamespace), since Kotlin cannot add nested classes
        to another module's type.
        """
        if self.overlay:
            return ''.join(convert_to_pascal_case(p) for p in namespace_parts) + 'Namespace'
        return 'ATProtoClient.' + '.'.join(convert_to_pascal_case(p) for p in namespace_parts)

    def generate_query_function(self) -> str:
        """Generate suspend function for query endpoint."""
        # Determine namespace
        parts = self.lexicon_id.split('.')
        namespace_parts = parts[:-1]
        function_name = self._to_camel_case(parts[-1])

        # Build namespace path
        namespace_path = '.'.join(convert_to_pascal_case(p) for p in namespace_parts)

        # Determine types
        has_parameters = 'parameters' in self.main_def
        parameters_type = f"{self.class_name}Parameters" if has_parameters else None
        output_type = f"{self.class_name}Output" if 'output' in self.main_def else None

        # Get encoding
        output_encoding = self.main_def.get('output', {}).get('encoding', 'application/json')

        return self.template_manager.query_template.render(
            receiver_type=self._receiver_type(namespace_parts),
            function_name=function_name,
            has_parameters=has_parameters,
            parameters_type=parameters_type,
            output_type=output_type,
            endpoint=self.lexicon_id,
            description=self.description,
            output_encoding=output_encoding,
            output_is_binary=self._is_binary_output(self.main_def.get('output')),
        )

    def generate_procedure_function(self) -> str:
        """Generate suspend function for procedure endpoint."""
        parts = self.lexicon_id.split('.')
        namespace_parts = parts[:-1]
        function_name = self._to_camel_case(parts[-1])

        namespace_path = '.'.join(convert_to_pascal_case(p) for p in namespace_parts)

        has_input = 'input' in self.main_def
        input_type = f"{self.class_name}Input" if has_input else None
        output_type = f"{self.class_name}Output" if 'output' in self.main_def else None

        input_encoding = self.main_def.get('input', {}).get('encoding', 'application/json') if has_input else None
        output_encoding = self.main_def.get('output', {}).get('encoding', 'application/json') if 'output' in self.main_def else None

        is_blob_upload = self.is_blob_upload()
        is_binary_data = has_input and input_encoding and input_encoding not in ['', 'application/json', '*/*']

        has_parameters = 'parameters' in self.main_def
        parameters_type = f"{self.class_name}Parameters" if has_parameters else None

        return self.template_manager.procedure_template.render(
            receiver_type=self._receiver_type(namespace_parts),
            function_name=function_name,
            has_input=has_input,
            has_parameters=has_parameters,
            parameters_type=parameters_type,
            input_type=input_type,
            output_type=output_type,
            endpoint=self.lexicon_id,
            description=self.description,
            is_blob_upload=is_blob_upload,
            is_binary_data=is_binary_data,
            input_encoding=input_encoding,
            output_encoding=output_encoding,
            output_is_binary=self._is_binary_output(self.main_def.get('output')),
        )

    def generate_subscription_function(self) -> str:
        """Generate Flow function for subscription endpoint."""
        parts = self.lexicon_id.split('.')
        namespace_parts = parts[:-1]
        function_name = self._to_camel_case(parts[-1])

        namespace_path = '.'.join(convert_to_pascal_case(p) for p in namespace_parts)

        has_parameters = 'parameters' in self.main_def
        parameters_type = f"{self.class_name}Parameters" if has_parameters else None

        union_type, union_refs = self._resolve_message_union()
        is_union = union_type is not None

        # When the schema is an inline union, the Flow element is the generated
        # sealed interface <Class>MessageUnion. A ref schema instead aliases
        # <Class>Message onto the named union def, so the alias is the stable
        # signature type while the def's own name carries the variants.
        message_union = union_type or f"{self.class_name}MessageUnion"
        message_type = (
            f"{self.class_name}MessageUnion"
            if union_type == f"{self.class_name}MessageUnion"
            else f"{self.class_name}Message"
        )

        # Build variant metadata for the CBOR header dispatch. Each ref becomes
        # a `when (header.t)` branch that decodes the payload into the matching
        # sealed-interface variant. Non-object refs (e.g. `type: bytes` targets)
        # resolve to a variant whose payload type isn't a @Serializable data
        # class — we fall through to Unexpected for those by omitting them from
        # variants (and a comment is emitted in the template).
        variants = []
        if is_union:
            raw_refs = union_refs
            short_names_seen = set()
            for raw_ref in raw_refs:
                if '#' in raw_ref:
                    base, fragment = raw_ref.split('#', 1)
                    short_name = convert_to_pascal_case(fragment)
                    header_tag = f"#{fragment}"
                else:
                    parts_ref = raw_ref.split('.')
                    short_name = convert_to_pascal_case(parts_ref[-1])
                    header_tag = raw_ref

                # Dedupe short names by falling back to the full type name
                variant_type = self.type_converter.convert_ref(raw_ref)
                if short_name in short_names_seen:
                    short_name = variant_type
                short_names_seen.add(short_name)

                # Skip refs whose target isn't an object (no @Serializable class
                # available). The sealed-interface generator already includes
                # them as variants, but the CBOR dispatch can't decode them
                # generically — leave them to the Unexpected branch.
                target_def = self._resolve_ref_def_type(raw_ref)
                if target_def not in ('object', None):
                    # Still include the variant (sealed interface carries it)
                    # but flag it so the template knows to skip decoding.
                    variants.append({
                        'header_tag': header_tag,
                        'short_name': short_name,
                        'payload_type': variant_type,
                        'decodable': False,
                    })
                else:
                    variants.append({
                        'header_tag': header_tag,
                        'short_name': short_name,
                        'payload_type': variant_type,
                        'decodable': True,
                    })

        return self.template_manager.subscription_template.render(
            receiver_type=self._receiver_type(namespace_parts),
            function_name=function_name,
            has_parameters=has_parameters,
            parameters_type=parameters_type,
            message_type=message_type,
            message_union=message_union,
            is_union=is_union,
            variants=variants,
            endpoint=self.lexicon_id,
            description=self.description
        )

    def _resolve_message_union(self):
        """Resolve the subscription message schema to (union type, raw refs).

        Handles an inline union schema and a `ref` schema delegating to a named
        union def. Refs inside such a def are fragments of *its* lexicon, not
        this one, so they're qualified before the caller converts them.
        Returns (None, None) when the message is not union-shaped.
        """
        schema = (self.main_def.get('message') or {}).get('schema') or {}
        schema_type = schema.get('type')

        if schema_type == 'union':
            return f"{self.class_name}MessageUnion", list(schema.get('refs', []))
        if schema_type != 'ref':
            return None, None

        ref = schema['ref']
        nsid, separator, fragment = ref.partition('#')
        if not nsid or nsid == self.lexicon_id:
            owner = self.lexicon_id
            target = self.defs.get(fragment if separator else 'main')
        else:
            owner = nsid
            registry = getattr(self.cycle_detector, 'schemas_by_ref', None)
            target = registry.get(ref) if registry is not None else None

        if not isinstance(target, dict) or target.get('type') != 'union':
            return None, None

        qualified_refs = [
            f"{owner}{r}" if r.startswith('#') else r
            for r in target.get('refs', [])
        ]
        return self.type_converter.convert_ref(ref), qualified_refs

    def _resolve_ref_def_type(self, ref: str) -> Optional[str]:
        """Return the lexicon def `type` for a ref, or None if unresolved."""
        if ref.startswith('#'):
            # Local ref — look up in self.defs
            name = ref[1:]
            target = self.defs.get(name)
            if isinstance(target, dict):
                return target.get('type')
        # External refs aren't resolved here; assume object.
        return 'object'

    def generate_all_unions(self):
        """Process all union types in the lexicon."""
        main_def = self.main_def
        if not main_def:
            return

        properties = main_def.get('properties', {})
        for prop_name, prop_schema in properties.items():
            if prop_schema.get('type') == 'union':
                raw_refs = prop_schema.get('refs', [])
                refs = [self.type_converter.convert_ref(r) for r in raw_refs]
                self.enum_generator.generate_sealed_interface_for_union(self.class_name, prop_name, refs, raw_refs=raw_refs)
            elif prop_schema.get('type') == 'array':
                item_schema = prop_schema.get('items', {})
                if item_schema.get('type') == 'union':
                    raw_refs = item_schema.get('refs', [])
                    refs = [self.type_converter.convert_ref(r) for r in raw_refs]
                    self.enum_generator.generate_sealed_interface_for_union_array(self.class_name, prop_name, refs, raw_refs=raw_refs)

    def _to_camel_case(self, s: str) -> str:
        """Convert to camelCase."""
        pascal = convert_to_pascal_case(s)
        if not pascal:
            return pascal
        return pascal[0].lower() + pascal[1:]

    @staticmethod
    def post_process_kotlin_code(code: str) -> str:
        """Post-process generated Kotlin code."""
        # Remove excessive blank lines
        lines = code.split('\n')
        processed = []
        prev_blank = False

        for line in lines:
            is_blank = not line.strip()
            if is_blank and prev_blank:
                continue
            processed.append(line)
            prev_blank = is_blank

        return '\n'.join(processed)
